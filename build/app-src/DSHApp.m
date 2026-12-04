//
//  DSHApp.m
//  最小外壳：起内核 + 用系统 Safari 进程显示网页。
//
//  为什么用 SFSafariViewController 而不是 WKWebView（关键！）：
//    iOS 16 rootless 上，手签越狱 App 的 WKWebView **无法启动 WebContent XPC**
//    （"Invalid connection identifier"），与 entitlements 无关。
//    我们之前连续 10 次内容进程被终止、自检都过不了，就是这个原因。
//    SFSafariViewController 把页面跑在**系统自己的 SafariViewService 进程**里，
//    同一个 Web UI 能可靠渲染。这是 yitenchen123/dsh-ios 真机验证过的方案。
//
//  为什么内核由 App 起：
//    这台设备上 launchd 注册成功但从不 spawn（active count 恒 0）；
//    而 App 能 exec bundle 内的 node（实测 rc=0）。
//
#import "DSHApp.h"

#import <SafariServices/SafariServices.h>
#import <stdarg.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <signal.h>
#import <string.h>

#import "DSHShell.h"
#import "DSHProc.h"
#import "DSHJIT.h"
#import "DSHGecko.h"

static NSString *const kInstall  = @"/var/jb/usr/lib/dsh";
static NSString *const kDataRoot = @"/var/mobile/Media/deepseek-harness";
static NSString *const kPort     = @"3080";

// 固定 token —— 与 patch-ios.js 里 processLaunchToken 的缺省值逐字一致。
// 裸 "/" 会 401；URL 必须带这个 token 才能 303 换 cookie 进页面。
static NSString *const kWebToken = @"dshios-fixed-token-8f3a2c";

#pragma mark - 日志

static void DSHResetLog(void) {
    NSString *path = [kDataRoot stringByAppendingPathComponent:@"logs/minimal.log"];
    [[NSFileManager defaultManager] createDirectoryAtPath:
        [path stringByDeletingLastPathComponent]
                 withIntermediateDirectories:YES attributes:nil error:NULL];
    [@"" writeToFile:path atomically:NO encoding:NSUTF8StringEncoding error:NULL];
}

static void DSHLog(NSString *fmt, ...) {
    static NSDateFormatter *df = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss";
        [[NSFileManager defaultManager] createDirectoryAtPath:
            [kDataRoot stringByAppendingPathComponent:@"logs"]
                                 withIntermediateDirectories:YES attributes:nil error:NULL];
    });
    va_list ap; va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[dsh] %@", msg);

    NSString *path = [kDataRoot stringByAppendingPathComponent:@"logs/minimal.log"];
    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [df stringFromDate:[NSDate date]], msg];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) { [data writeToFile:path atomically:NO]; return; }
    @try { [fh seekToEndOfFile]; [fh writeData:data]; } @catch (NSException *e) {}
    [fh closeFile];
}

void DSHAppendLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    DSHLog(@"%@", msg);
}

#pragma mark - 探活（只认 2xx/3xx，401 不算就绪）

static NSInteger DSHProbeStatus(void) {
    NSString *urlStr = [NSString stringWithFormat:
                        @"http://127.0.0.1:%@/?token=%@", kPort, kWebToken];
    NSMutableURLRequest *req = [NSMutableURLRequest
        requestWithURL:[NSURL URLWithString:urlStr]
           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
       timeoutInterval:3];
    req.HTTPMethod = @"GET";
    // 用同步请求，简单可靠。NSURLSession 在 App 进程里能用（之前 200 已验证）。
    NSHTTPURLResponse *resp = nil;
    [NSURLConnection sendSynchronousRequest:req returningResponse:&resp error:NULL];
    return resp ? (NSInteger)resp.statusCode : -1;
}

#pragma mark - Root VC：一个 status label + 起内核 + present Safari

@interface DSHRootVC : UIViewController <SFSafariViewControllerDelegate>
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) SFSafariViewController *safari;
@property (nonatomic, assign) NSInteger tries;
@property (nonatomic, assign) BOOL starting;
// 已经呈现过渲染视图 —— 防止 poll 继续跑导致重复 present
@property (nonatomic, assign) BOOL presented;
// 复用了旧内核但探测一直失败时，强制重开一次（只做一次，避免死循环）
@property (nonatomic, assign) BOOL retriedKernel;
// 诊断用：spawn 的结果，失败时直接显示到屏幕上
@property (nonatomic, assign) int spawnRC;
@property (nonatomic, assign) pid_t spawnPID;
@property (nonatomic, copy)   NSString *nodePathUsed;
@end

@implementation DSHRootVC

- (void)viewDidLoad {
    [super viewDidLoad];
    DSHResetLog();
    self.view.backgroundColor = [UIColor colorWithRed:0.043 green:0.055 blue:0.078 alpha:1.0];

    UIDevice *dev = [UIDevice currentDevice];
    DSHLog(@"========== 本次启动 ==========");
    DSHLog(@"Safari 外壳 | iOS %@ / %@ | build %@",
           dev.systemVersion, dev.model,
           [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?");

    self.spinner = [[UIActivityIndicatorView alloc]
                    initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    self.spinner.color = [UIColor whiteColor];
    self.spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.spinner];

    self.status = [[UILabel alloc] init];
    self.status.text = @"正在启动…";
    self.status.textColor = [UIColor whiteColor];
    self.status.textAlignment = NSTextAlignmentCenter;
    self.status.numberOfLines = 0;
    // 诊断信息可能有十几行，用等宽小字号，保证能看清又不溢出
    self.status.font = [UIFont monospacedSystemFontOfSize:12 weight:UIFontWeightRegular];
    self.status.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.status];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.spinner.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
        [self.spinner.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor constant:-30],
        [self.status.topAnchor constraintEqualToAnchor:self.spinner.bottomAnchor constant:16],
        [self.status.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:32],
        [self.status.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-32],
        [self.status.centerXAnchor constraintEqualToAnchor:safe.centerXAnchor],
    ]];
    [self.spinner startAnimating];

    // 回前台：内核还在就重新探测；版本变了就重开
    [[NSNotificationCenter defaultCenter]
        addObserverForName:UIApplicationWillEnterForegroundNotification
                    object:nil queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *n) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || self.safari) return;   // Safari 已经开着就不用管
            if (self.starting) {
                DSHLog(@"回前台：内核正在重启，跳过本次探测");
                return;
            }
            NSString *installed = [self installedVersion];
            NSString *running = [DSHProc recordedKernelVersion];
            if (installed.length > 0 && running.length > 0
                && ![running isEqualToString:installed]) {
                DSHLog(@"回前台发现版本不一致（跑 %@ / 装 %@），重开内核", running, installed);
                dispatch_async(dispatch_get_main_queue(), ^{ [self startKernel]; });
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{ [self poll]; });
            }
        });
    }];

    [self startKernel];
}

#pragma mark 起内核

- (nullable NSString *)installedVersion {
    NSString *p = [kInstall stringByAppendingPathComponent:@"VERSION"];
    NSString *v = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
    v = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return v.length > 0 ? v : nil;
}

- (void)startKernel {
    if (self.starting) { DSHLog(@"startKernel 重入，忽略"); return; }
    self.starting = YES;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ self.starting = NO; });

    NSString *installed = [self installedVersion];

    // ── 内核检测（每一步都记日志，出问题能一眼看出卡在哪）──
    pid_t running = [DSHProc kernelPid];
    DSHLog(@"内核检测: pidfile=%d", running);
    if (running <= 0) {
        DSHLog(@"内核检测: pidfile 里没有记录 → 需要启动");
    } else {
        BOOL alive = (kill(running, 0) == 0);
        DSHLog(@"内核检测: pid=%d 存活=%@", running, alive ? @"是" : @"否");
        if (alive) {
            // 光看 kill(pid,0) 不够 —— PID 会被系统回收再分配给别的进程，
            // 那时它「活着」但不是我们的内核。必须核对可执行路径。
            BOOL mine = [DSHProc isKernelPid:running];
            DSHLog(@"内核检测: pid=%d 是不是我们的内核=%@", running, mine ? @"是" : @"否");
            if (!mine) {
                DSHLog(@"内核检测: PID 已被别的进程复用（过期 pidfile）→ 当作没有内核");
                running = 0;
            }
        } else {
            DSHLog(@"内核检测: 进程已退出（过期 pidfile）→ 当作没有内核");
            running = 0;
        }
    }

    BOOL alive = (running > 0);
    if (alive) {
        NSString *runningVer = [DSHProc recordedKernelVersion];
        if (installed.length > 0 && [runningVer isEqualToString:installed]) {
            DSHLog(@"复用已有内核 %@ pid=%d", runningVer, running);
            [self poll];
            return;
        }
        DSHLog(@"内核版本不符（跑 %@ / 装 %@），停掉重开", runningVer ?: @"?", installed ?: @"?");
    }

    DSHLog(@"清理旧内核并启动 %@", installed ?: @"(未知版本)");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [DSHProc killAllKernelsWait:3];
        usleep(600 * 1000);

        NSString *node = [self nodePath];
        if (node.length == 0) {
            dispatch_async(dispatch_get_main_queue(), ^{
                self.status.text = @"找不到 node（DSH.app/runtime/node）";
            });
            return;
        }
        NSString *binJS = [kInstall stringByAppendingPathComponent:
                           @"node_modules/@deepseek-ai/dsh/lib/bin.js"];
        NSString *shim  = [kInstall stringByAppendingPathComponent:@"fetch-shim.cjs"];
        NSString *img   = [kInstall stringByAppendingPathComponent:@"ios-image-shim.mjs"];
        NSMutableArray *args = [NSMutableArray arrayWithArray:@[ @"--jitless", @"--require", shim ]];
        if ([[NSFileManager defaultManager] fileExistsAtPath:img])
            [args addObjectsFromArray:@[ @"--import", img ]];
        [args addObjectsFromArray:@[ @"--expose-internals", binJS,
                                     @"web", @"--no-open", @"--port", kPort ]];

        // kernelEnv 里 TMPDIR 指向 cache/tmp，但没人创建 ——
        // dsh-spill-local 启动时要 mkdtemp，目录不存在会 ENOENT，
        // 导致 "1 entry did not activate"。
        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray *needDirs = @[
            @"cache", @"cache/tmp", @"cache/pnpm", @"cache/pnpm-data",
            @"cache/pnpm-cache", @"cache/pnpm/store", @"cache/npm-cache",
            @"config", @"data", @"logs", @"workspaces",
        ];
        for (NSString *sub in needDirs) {
            NSString *full = [kDataRoot stringByAppendingPathComponent:sub];
            if (![fm fileExistsAtPath:full]) {
                [fm createDirectoryAtPath:full
                    withIntermediateDirectories:YES
                                     attributes:nil
                                          error:NULL];
            }
        }

        NSString *logPath = [kDataRoot stringByAppendingPathComponent:@"logs/app-spawn.log"];
        pid_t pid = 0;
        int rc = [DSHShell spawnDetached:node args:args logPath:logPath
                                     env:[self kernelEnv] suspended:YES pid:&pid];
        DSHLog(@"spawn node rc=%d pid=%d", rc, pid);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.spawnRC = rc;
            self.spawnPID = pid;
            self.nodePathUsed = node;
        });
        if (rc == 0 && pid > 0) {
            [DSHJIT enableForPid:pid];       // nowasm 档不需要 JIT，试一次记录用
            kill(pid, SIGCONT);
            [DSHProc rememberSpawnedPid:pid];
            [DSHProc writeKernelPid:pid version:[self installedVersion]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ [self poll]; });
    });
}

- (nullable NSString *)nodePath {
    NSString *inBundle = [[[NSBundle mainBundle] bundlePath]
                          stringByAppendingPathComponent:@"runtime/node"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:inBundle]) return inBundle;
    NSString *legacy = [kInstall stringByAppendingPathComponent:@"bin/node"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:legacy]) return legacy;
    return nil;
}

- (NSDictionary<NSString *, NSString *> *)kernelEnv {
    NSString *cache = [kDataRoot stringByAppendingPathComponent:@"cache"];
    return @{
        @"HOME": @"/var/mobile",
        @"PATH": @"/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        @"NODE_PATH": [kInstall stringByAppendingPathComponent:@"node_modules"],
        @"DSH_NODE": [self nodePath] ?: [kInstall stringByAppendingPathComponent:@"bin/node"],
        @"DSH_ROOT": kDataRoot,
        @"DSH_HOME": [kDataRoot stringByAppendingPathComponent:@"data"],
        @"DSH_CONFIG_DIR": [kDataRoot stringByAppendingPathComponent:@"config"],
        @"DSH_WORKSPACES_DIR": [kDataRoot stringByAppendingPathComponent:@"workspaces"],
        @"DSH_LOG_DIR": [kDataRoot stringByAppendingPathComponent:@"logs"],
        @"DSH_CACHE_DIR": cache,
        @"DSH_WEB_TOKEN": kWebToken,       // 固定 token —— 与服务端补丁一致
        @"PIDFILE": [kDataRoot stringByAppendingPathComponent:@"config/kernel.pid"],
        @"PNPM_HOME": [cache stringByAppendingPathComponent:@"pnpm"],
        @"XDG_DATA_HOME": [cache stringByAppendingPathComponent:@"pnpm-data"],
        @"XDG_CACHE_HOME": [cache stringByAppendingPathComponent:@"pnpm-cache"],
        @"npm_config_cache": [cache stringByAppendingPathComponent:@"npm-cache"],
        @"npm_config_store_dir": [cache stringByAppendingPathComponent:@"pnpm/store"],
        @"TMPDIR": [cache stringByAppendingPathComponent:@"tmp"],
        @"LANG": @"en_US.UTF-8",
    };
}

#pragma mark 等端口 → present Safari

/// 把关键诊断信息拼成屏幕文字 —— 设备上没终端，只能靠这个截图定位。
- (NSString *)diagnosticText:(NSInteger)code {
    NSMutableString *t = [NSMutableString string];
    [t appendFormat:@"内核未就绪（HTTP %ld，%ld 秒）\n\n", (long)code, (long)self.tries];
    [t appendFormat:@"spawn rc=%d  pid=%d\n", self.spawnRC, (int)self.spawnPID];

    if (self.spawnRC != 0) {
        [t appendFormat:@"\n⚠ spawn 失败 rc=%d (%s)\n",
            self.spawnRC, strerror(self.spawnRC)];
        [t appendFormat:@"node: %@\n", self.nodePathUsed ?: @"(无)"];
        [t appendFormat:@"\n常见原因：\n"];
        [t appendFormat:@"  1 EPERM  → 沙盒拒绝 / 签名不被认可\n"];
        [t appendFormat:@"  2 ENOENT → 文件不存在\n"];
        [t appendFormat:@"  13 EACCES→ 不可执行 / 签名无效\n"];
        [t appendFormat:@"  8 ENOEXEC→ 不是可执行文件\n"];
        // 顺带报告 node 文件本身的状态，省得再猜
        NSString *np = self.nodePathUsed;
        if (np.length > 0) {
            NSFileManager *fm = [NSFileManager defaultManager];
            BOOL exists = [fm fileExistsAtPath:np];
            BOOL x = [fm isExecutableFileAtPath:np];
            NSDictionary *at = [fm attributesOfItemAtPath:np error:NULL];
            [t appendFormat:@"\n文件检查：\n"];
            [t appendFormat:@"  存在=%@ 可执行=%@ 大小=%@\n",
                exists ? @"是" : @"否",
                x ? @"是" : @"否",
                at ? @([at[NSFileSize] unsignedLongLongValue]) : @"?"];
        }
    } else if (self.spawnPID > 0) {
        int alive = (kill(self.spawnPID, 0) == 0);
        [t appendFormat:@"进程存活: %@\n", alive ? @"是（但端口没监听）" : @"否（已退出）"];
    }

    // app-spawn.log 最后几行
    NSString *log = [kDataRoot stringByAppendingPathComponent:@"logs/app-spawn.log"];
    NSString *body = [NSString stringWithContentsOfFile:log
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if (body.length > 0) {
        NSArray *lines = [body componentsSeparatedByString:@"\n"];
        NSUInteger n = lines.count;
        NSUInteger from = (n > 6) ? (n - 6) : 0;
        [t appendFormat:@"\n--- app-spawn.log ---\n"];
        for (NSUInteger i = from; i < n; i++) {
            NSString *l = lines[i];
            if (l.length > 200) l = [l substringToIndex:200];
            if (l.length > 0) [t appendFormat:@"%@\n", l];
        }
    } else {
        [t appendFormat:@"\n(app-spawn.log 为空或不存在)\n"];
    }
    return t;
}

/// Gecko 呈现后延迟检查渲染进程在不在。
///
/// Gecko 的网页渲染跑在独立子进程（Reynard Helper.appex）里。
/// 如果那个进程起不来，主进程一切正常但界面永远白屏 ——
/// 日志里也不会有「子进程启动」，光看日志很容易误判成渲染问题。
- (void)checkGeckoChildProcess {
    // 先把 appex 本身的状态打出来 —— 扩展不存在的话后面全是白费
    NSString *appex = [[[NSBundle mainBundle] bundlePath]
        stringByAppendingPathComponent:@"PlugIns/Reynard Helper.appex"];
    NSString *exe = [appex stringByAppendingPathComponent:@"Reynard Helper"];
    NSFileManager *fm = [NSFileManager defaultManager];
    DSHLog(@"[gecko] appex 检查: 目录=%@ 可执行=%@",
           [fm fileExistsAtPath:appex] ? @"有" : @"无",
           [fm isExecutableFileAtPath:exe] ? @"是" : @"否");

    NSArray *procs = [DSHProc allProcesses];
    NSMutableArray *hits = [NSMutableArray array];
    for (NSDictionary *p in procs) {
        NSString *name = p[@"name"] ?: @"";
        NSString *path = p[@"path"] ?: @"";
        if ([name containsString:@"Reynard"] ||
            [name containsString:@"Helper"] ||
            [path containsString:@"Reynard Helper"]) {
            [hits addObject:[NSString stringWithFormat:@"%@(pid=%@)", name, p[@"pid"] ?: @"?"]];
        }
    }
    if (hits.count > 0) {
        DSHLog(@"[gecko] 渲染进程在跑: %@", [hits componentsJoinedByString:@", "]);
    } else {
        DSHLog(@"[gecko] ✗✗ 找不到渲染进程（Reynard Helper）—— 这就是白屏的原因");
        DSHLog(@"[gecko]    可能原因：");
        DSHLog(@"[gecko]    1. appex 没注册 → 重装 deb（postinst 会 pluginkit -a）");
        DSHLog(@"[gecko]    2. appex 签名/entitlement 不对");
        DSHLog(@"[gecko]    3. 需要重启 SpringBoard 让 pluginkit 生效");
    }
}

- (void)poll {
    if (self.presented) { return; }   // 已经渲染了，别再探测

    // 内核正在被 kill / 重启时，端口上可能还有「旧内核」在应答。
    // 这时候拿到 200 是假的 —— 一旦 Gecko 开始加载，旧内核正好被杀，
    // 前端拉插件全部失败，界面就卡在 loading。
    if (self.starting) {
        DSHLog(@"探测跳过：内核正在重启");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self poll]; });
        return;
    }

    self.tries += 1;
    NSInteger code = DSHProbeStatus();
    DSHLog(@"探测 #%ld → HTTP %ld", (long)self.tries, (long)code);
    if (code >= 200 && code < 400) {
        self.presented = YES;
        // 渲染路径优先级：
        //   1) 内嵌 Gecko（GeckoShell.framework + Reynard Helper.appex）
        //      —— 这是目标形态：一个 App，Gecko 作为 framework 在里面
        //   2) gecko-shell 独立 App（gsh:// scheme）
        //   3) Reynard 原版（reynard:// scheme）
        //   4) SFSafariViewController（系统 Safari 兜底）
        // WKWebView 在本设备不可用（手签 App 起不了 WebContent XPC）。
        if ([self presentEmbeddedGecko]) {
            // 立刻查一次（渲染进程通常还没起，但能确认 appex 在不在），
            // 3 秒后再查一次（那时该起来了）
            [self checkGeckoChildProcess];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [self checkGeckoChildProcess]; });
            return;
        }
        if ([self openInGeckoShell]) return;
        if ([self openInReynard]) return;
        DSHLog(@"内核就绪，present SFSafariViewController");
        [self presentSafari];
        return;
    }
    // 复用了「看起来活着」的内核，但 30 秒都探测不到 ——
    // 说明那个进程已经不是能用的内核了（内部卡死、端口没监听等）。
    // 强制清掉重开一次，而不是干等到 100 次。
    if (self.tries == 20 && !self.retriedKernel) {
        self.retriedKernel = YES;
        DSHLog(@"探测 20 次仍失败，强制重开内核（不复用）");
        self.tries = 0;
        self.starting = NO;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [DSHProc killAllKernelsWait:3];
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self startKernel]; });
        self.status.text = @"内核无响应，正在重开…";
        return;
    }

    if (self.tries > 100) {
        self.status.text = [self diagnosticText:code];
        return;
    }
    if (self.tries <= 5) {
        self.status.text = [NSString stringWithFormat:
            @"正在启动内核…（HTTP %ld，%ld 秒）", (long)code, (long)self.tries];
    } else {
        // 超过 5 秒还没起来，把诊断信息直接显示到屏幕上
        self.status.text = [self diagnosticText:code];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self poll]; });
}

/// 用内嵌的 Gecko 渲染页面（目标形态）。
///
/// GeckoShell.framework 提供 [GSHShell makeViewControllerWithURL:]，
/// 内部创建 GeckoSession 并把 engineView 铺满全屏。
/// framework 或 GeckoView 缺失时返回 NO，由后续路径兜底。
- (BOOL)presentEmbeddedGecko {
    if (![DSHGecko available]) {
        DSHLog(@"内嵌 Gecko 不可用，走后续渲染路径");
        return NO;
    }
    NSString *page = [NSString stringWithFormat:
        @"http://127.0.0.1:%@/?token=%@", kPort, kWebToken];
    UIViewController *vc = [DSHGecko makeViewControllerWithURL:page];
    if (vc == nil) {
        DSHLog(@"Gecko 视图控制器创建失败");
        return NO;
    }
    DSHLog(@"用内嵌 Gecko 渲染: %@（引擎 %@）", page, [DSHGecko geckoVersion] ?: @"?");
    vc.modalPresentationStyle = UIModalPresentationFullScreen;
    [self presentViewController:vc animated:NO completion:^{
        [self.spinner stopAnimating];
    }];
    return YES;
}

/// 用 gecko-shell 打开页面。
///
/// gecko-shell 是我们 fork Reynard 改的纯 Gecko 渲染框架，
/// 注册了 gsh:// scheme。它不碰内核，只负责渲染 URL 并全屏。
/// 内核由本 App 起（见 startKernel），起来后把带 token 的 URL 交给它。
- (BOOL)openInGeckoShell {
    NSString *page = [NSString stringWithFormat:
        @"http://127.0.0.1:%@/?token=%@", kPort, kWebToken];
    NSURL *url = [NSURL URLWithString:
        [NSString stringWithFormat:@"gsh://open?url=%@",
            [page stringByAddingPercentEncodingWithAllowedCharacters:
                [NSCharacterSet URLQueryAllowedCharacterSet]]]];

    UIApplication *app = [UIApplication sharedApplication];
    if (![app canOpenURL:url]) {
        DSHLog(@"gecko-shell 未安装（canOpenURL=NO）");
        return NO;
    }
    DSHLog(@"唤起 gecko-shell: %@", url.absoluteString);
    [app openURL:url options:@{} completionHandler:^(BOOL ok) {
        DSHLog(@"gecko-shell openURL 结果: %@", ok ? @"成功" : @"失败");
    }];
    return YES;
}

/// 用 Reynard（Gecko 内核浏览器）打开页面。
/// 它注册了 reynard:// scheme 和 http/https，通过
/// reynard://open?url=<encoded> 可以把任意 URL 甩给它，
/// 在它自己的 Gecko 进程里全屏渲染 —— 绕开我们 App 起不了 WebContent 的问题。
/// 返回 YES 表示成功唤起。
- (BOOL)openInReynard {
    NSString *page = [NSString stringWithFormat:
        @"http://127.0.0.1:%@/?token=%@", kPort, kWebToken];
    NSURL *reynardURL = [NSURL URLWithString:
        [NSString stringWithFormat:@"reynard://open?url=%@",
            [page stringByAddingPercentEncodingWithAllowedCharacters:
                [NSCharacterSet URLQueryAllowedCharacterSet]]]];

    UIApplication *app = [UIApplication sharedApplication];
    if (![app canOpenURL:reynardURL]) {
        DSHLog(@"Reynard 未安装（canOpenURL=NO），走 Safari 兜底");
        return NO;
    }
    DSHLog(@"唤起 Reynard: %@", reynardURL.absoluteString);
    if (@available(iOS 10.0, *)) {
        [app openURL:reynardURL options:@{} completionHandler:^(BOOL ok) {
            DSHLog(@"Reynard openURL 结果: %@", ok ? @"成功" : @"失败");
        }];
    } else {
        [app openURL:reynardURL];
    }
    return YES;
}

- (void)presentSafari {
    if (self.safari) return;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:
        @"http://127.0.0.1:%@/?token=%@", kPort, kWebToken]];
    DSHLog(@"present %@", url.absoluteString);

    SFSafariViewControllerConfiguration *cfg = [[SFSafariViewControllerConfiguration alloc] init];
    cfg.barCollapsingEnabled = YES;
    SFSafariViewController *safari = [[SFSafariViewController alloc]
        initWithURL:url configuration:cfg];
    safari.delegate = self;
    safari.preferredBarTintColor = [UIColor colorWithRed:0.043 green:0.055 blue:0.078 alpha:1.0];
    safari.preferredControlTintColor = [UIColor whiteColor];
    safari.dismissButtonStyle = SFSafariViewControllerDismissButtonStyleClose;
    safari.modalPresentationStyle = UIModalPresentationFullScreen;
    self.safari = safari;
    [self presentViewController:safari animated:YES completion:^{
        [self.spinner stopAnimating];
    }];
}

#pragma mark SFSafariViewControllerDelegate

- (void)safariViewControllerDidFinish:(SFSafariViewController *)controller {
    DSHLog(@"Safari 被关闭");
    self.safari = nil;
    // 关掉后重新显示连接界面，可以再打开
    [self.spinner startAnimating];
    self.status.text = @"正在连接…";
    [self poll];
}

@end

#pragma mark - AppDelegate

// 注意：这个 AppDelegate 在 Gecko 可用时**不会被使用** ——
// Gecko 的 nsAppShell 会调 UIApplicationMain(..., @"AppShellDelegate")，
// 用它的 delegate。窗口和界面全部由下面的 SceneDelegate 提供。
//
// 保留它是为了 Gecko 不可用时的兜底路径（我们自己调 UIApplicationMain）。
@implementation DSHAppDelegate

- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    DSHLog(@"AppDelegate didFinishLaunching（有 scene manifest 时不建窗口）");
    return YES;
}

@end

#pragma mark - SceneDelegate

@implementation DSHSceneDelegate

- (void)scene:(UIScene *)scene
willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:[UIWindowScene class]]) {
        DSHLog(@"⚠ scene 不是 UIWindowScene，无法建窗口");
        return;
    }
    UIWindowScene *ws = (UIWindowScene *)scene;

    DSHLog(@"SceneDelegate 已连接，建窗口");
    self.window = [[UIWindow alloc] initWithWindowScene:ws];
    self.window.rootViewController = [[DSHRootVC alloc] init];
    [self.window makeKeyAndVisible];
    DSHLog(@"窗口已显示 %@", NSStringFromCGRect(self.window.bounds));
}

- (void)sceneDidBecomeActive:(UIScene *)scene {
    DSHLog(@"scene 进入活跃状态");
}

@end
