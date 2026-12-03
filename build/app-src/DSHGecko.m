//
//  DSHGecko.m
//
#import "DSHGecko.h"
#import "DSHApp.h"
#import <string.h>
#import <dlfcn.h>
#import <spawn.h>
#import <sys/wait.h>
#import <signal.h>

extern char **environ;

// persona 私有 API：iOS SDK 不声明，但越狱/平台 App 可用。
// 抄自 Reynard 的用法（它的 Shared/Utils.m 也是直接调，靠 private header）。
#define POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE 1
extern int posix_spawnattr_set_persona_np(const posix_spawnattr_t * __restrict,
                                          uid_t, uint32_t);
extern int posix_spawnattr_set_persona_uid_np(const posix_spawnattr_t * __restrict,
                                              uid_t);
extern int posix_spawnattr_set_persona_gid_np(const posix_spawnattr_t * __restrict,
                                              gid_t);

/// 以 root 身份 spawn 子进程（persona 私有 API）。
///
/// 为什么需要 root：ptrace_jit helper 里有 `if (getuid() != 0) return 1;`，
/// 它必须以 root 运行才能 ptrace 附着到 Gecko 的引擎子进程，给那个进程打上
/// CS_DEBUGGED → JIT 才能用。这套做法和 Reynard 的 Shared/Utils.m 一致，
/// 依赖 com.apple.private.persona-mgmt entitlement（已加进 entitlements.plist）。
static int DSH_spawnRoot(NSString *path, NSArray<NSString *> *args) {
    NSMutableArray<NSString *> *arguments = args.mutableCopy ?: [NSMutableArray new];
    [arguments insertObject:path atIndex:0];

    NSUInteger count = arguments.count;
    char **argv = calloc(count + 1, sizeof(char *));
    for (NSUInteger i = 0; i < count; i++) argv[i] = strdup(arguments[i].UTF8String);

    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_set_persona_np(&attributes, 99, POSIX_SPAWN_PERSONA_FLAGS_OVERRIDE);
    posix_spawnattr_set_persona_uid_np(&attributes, 0);
    posix_spawnattr_set_persona_gid_np(&attributes, 0);

    pid_t taskPID = 0;
    int err = posix_spawn(&taskPID, path.fileSystemRepresentation, NULL, &attributes, argv, NULL);

    posix_spawnattr_destroy(&attributes);
    for (NSUInteger i = 0; i < count; i++) free(argv[i]);
    free(argv);

    if (err != 0) return err;

    int status = 0;
    waitpid(taskPID, &status, 0);
    if (WIFEXITED(status)) return WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return 128 + WTERMSIG(status);
    return 0;
}

static void *gFrameworkHandle = NULL;
static BOOL gBootstrapped = NO;

typedef void (*DSHBootstrapFn)(int32_t argc, char * _Nullable * _Nullable argv);
typedef const char *(*DSHVersionFn)(void);

@implementation DSHGecko

+ (NSString *)frameworkPath {
    return [[[NSBundle mainBundle] bundlePath]
            stringByAppendingPathComponent:@"Frameworks/GeckoShell.framework/GeckoShell"];
}

+ (BOOL)loadFramework {
    if (gFrameworkHandle != NULL) return YES;

    NSString *path = [self frameworkPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        NSLog(@"[gecko] 没有 GeckoShell.framework（%@）", path);
        return NO;
    }

    gFrameworkHandle = dlopen(path.fileSystemRepresentation, RTLD_NOW);
    if (gFrameworkHandle == NULL) {
        const char *err = dlerror();
        NSLog(@"[gecko] dlopen 失败: %s", err ? err : "unknown");
        return NO;
    }
    NSLog(@"[gecko] GeckoShell.framework 已加载");
    return YES;
}

+ (BOOL)available {
    if (![self loadFramework]) return NO;
    // GeckoView.framework 必须也在，否则 Swift 侧的 import 会失败
    if (NSClassFromString(@"GSHShell") == nil) {
        NSLog(@"[gecko] 找不到 GSHShell 类（GeckoView 可能没嵌进去）");
        return NO;
    }
    return YES;
}

+ (BOOL)bootstrapWithArgc:(int)argc argv:(char **)argv {
    if (gBootstrapped) return YES;
    if (![self loadFramework]) return NO;

    DSHBootstrapFn fn = (DSHBootstrapFn)dlsym(gFrameworkHandle, "gsh_bootstrap");
    if (fn == NULL) {
        NSLog(@"[gecko] dlsym gsh_bootstrap 失败");
        return NO;
    }

    NSLog(@"[gecko] 初始化 Gecko 运行时…");
    [self startObservingGeckoChildProcesses];
    fn((int32_t)argc, argv);
    gBootstrapped = YES;
    NSLog(@"[gecko] Gecko 运行时初始化完成，版本 %@", [self geckoVersion] ?: @"?");
    return YES;
}

+ (NSString *)geckoVersion {
    if (gFrameworkHandle == NULL) return nil;
    DSHVersionFn fn = (DSHVersionFn)dlsym(gFrameworkHandle, "gsh_gecko_version");
    if (fn == NULL) return nil;
    const char *v = fn();
    return v ? [NSString stringWithUTF8String:v] : nil;
}

/// Gecko 的引擎子进程一启动，就 spawn ptrace helper 给它开 JIT。
/// 通知名和字段与 Reynard 的 JITController 保持一致。
+ (void)enableJITForChildPID:(int32_t)pid {
    if (pid <= 0) return;

    // 去重：同一个 pid 只 attach 一次。
    // Gecko 会为 gpu/tab/rdd 各起一个子进程，而且页面重载时还会再起，
    // 同一个 pid 收到多次通知时重复 spawn ptrace helper 只会互相干扰。
    static NSMutableSet<NSNumber *> *attached = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ attached = [NSMutableSet set]; });
    @synchronized (attached) {
        if ([attached containsObject:@(pid)]) {
            DSHAppendLog(@"[gecko] pid=%d 已经开过 JIT，跳过", pid);
            return;
        }
        [attached addObject:@(pid)];
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath];
    NSString *helper = nil;
    for (NSString *name in @[ @"jb_ptrace_jit", @"ts_ptrace_jit" ]) {
        NSString *candidate = [bundlePath stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:candidate]) { helper = candidate; break; }
    }
    if (helper == nil) {
        DSHAppendLog(@"[gecko] ✗ 找不到 ptrace_jit helper —— JIT 开不了，"
                      "Gecko 会退回解释器模式（渲染极慢甚至白屏）");
        return;
    }

    DSHAppendLog(@"[gecko] 准备给子进程 pid=%d 开 JIT（helper=%@）", pid, helper.lastPathComponent);
    // 确认这个 pid 现在真的存在，且确实是我们 bundle 里的引擎进程
    if (kill(pid, 0) != 0) {
        DSHAppendLog(@"[gecko] ✗ pid=%d 已经不存在了（通知到处理之间就退出了），跳过", pid);
        return;
    }
    int rc = DSH_spawnRoot(helper, @[ [NSString stringWithFormat:@"%d", pid] ]);
    if (rc == 0) {
        DSHAppendLog(@"[gecko] ✓ ptrace_jit 已启动 pid=%d", pid);
    } else {
        DSHAppendLog(@"[gecko] ✗ ptrace_jit 启动失败 rc=%d (%s) —— "
                      "Gecko 将跑在解释器模式", rc, strerror(rc));
    }
}

+ (void)startObservingGeckoChildProcesses {
    static BOOL observing = NO;
    if (observing) return;
    observing = YES;

    [[NSNotificationCenter defaultCenter]
        addObserverForName:@"GeckoRuntime.ChildProcessDidStart"
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        NSNumber *pidNum = note.userInfo[@"pid"];
        NSString *type = note.userInfo[@"processType"];
        DSHAppendLog(@"[gecko] 子进程启动 pid=%@ type=%@", pidNum, type ?: @"?");
        if (pidNum != nil) [self enableJITForChildPID:pidNum.intValue];
    }];
}

+ (UIViewController *)makeViewControllerWithURL:(NSString *)url {
    if (![self available]) return nil;

    Class cls = NSClassFromString(@"GSHShell");
    SEL sel = NSSelectorFromString(@"makeViewControllerWithURL:");
    if (cls == nil || ![cls respondsToSelector:sel]) {
        DSHAppendLog(@"[gecko] ✗ GSHShell 不支持 makeViewControllerWithURL:");
        return nil;
    }

    DSHAppendLog(@"[gecko] 创建 Gecko 视图控制器: %@", url);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    id vc = [cls performSelector:sel withObject:url];
#pragma clang diagnostic pop
    return [vc isKindOfClass:[UIViewController class]] ? (UIViewController *)vc : nil;
}

@end
