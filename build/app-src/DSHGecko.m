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
    /*
     * 不再由 dsh 自己给引擎子进程开 JIT。
     *
     * gecko-shell 的 main 分支（embed-kit）在 gsh_bootstrap 之后
     * **自动接管** JIT attach，而且实现比我们原来那份完善：
     *   · 有 pid 去重（同一个 pid 只 attach 一次）
     *   · 有探活（通知到处理之间子进程可能已退出）
     *   · 失败会写明确日志
     *
     * 两边同时 attach 会互相干扰 —— 这是之前一直用 legacy 分支的原因。
     * 现在只保留框架那一份。
     */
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
