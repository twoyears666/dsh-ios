//
//  DSHApp.m
//  最小外壳：起内核 + 用内嵌 Gecko 渲染网页。
//
//  为什么是 Gecko，不是 WebKit：
//    iOS 16 rootless 上，手签越狱 App 的 WKWebView **无法启动 WebContent XPC**
//    （"Invalid connection identifier"），与 entitlements 无关 ——
//    实测内容进程连续 10 次被终止、连 <h1>dsh-ok</h1> 都渲染不出来。
//    SFSafariViewController 同样走 WebKit，也打不开。
//    改用 Gecko（GeckoView.framework + Reynard Helper.appex 内嵌进本 App），
//    实测能稳定渲染。
//
//  为什么内核由 App 起：
//    这台设备上 launchd 注册成功但从不 spawn（active count 恒 0）；
//    而 App 能 exec bundle 内的 node（实测 rc=0）。
//
#import "DSHApp.h"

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

/// 探测内核是否就绪。
///
/// ⚠ 用裸 socket 而不是 NSURLConnection。
///
/// 真机日志（rc17）里出现过：内核明明已经打印了
///     dsh web: http://127.0.0.1:3080/?token=...
/// 但 App 这边 40 次探测**全是 -1**，直到最后才变成 404。
/// NSURLConnection 的同步请求在这里不可靠：
///   · sendSynchronousRequest 在 iOS 9 起已弃用
///   · 它有自己的连接池 / 缓存 / 重试逻辑，连一个刚起来的本地服务
///     容易卡在「连接建立中」而不返回
///   · timeoutInterval 对同步请求不总是生效
///
/// 裸 socket 只做一件事：connect + 发一个极简 GET + 读第一行状态码。
/// 没有缓存、没有连接池、没有 ATS（ATS 只管 URL Loading System）。
/// 超时用 SO_SNDTIMEO/SO_RCVTIMEO 精确控制。
static NSInteger DSHProbeStatus(void) {
    int sock = socket(AF_INET, SOCK_STREAM, 0);
    if (sock < 0) return -1;

    // 200ms 连接超时、1s 读超时 —— 本地回环足够
    struct timeval tv;
    tv.tv_sec = 0; tv.tv_usec = 200000;
    setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    tv.tv_sec = 1; tv.tv_usec = 0;
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)kPort.intValue);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    NSInteger status = -1;
    if (connect(sock, (struct sockaddr *)&addr, sizeof(addr)) == 0) {
        // 用 HTTP/1.1 + Host 带端口。dsh 的 authorizeIndex 会看
        // Host 头做回环判定（真机上 socket.remoteAddress 拿不到），
        // Host 里不带端口时某些路由匹配会走到 404 分支。
        NSString *req = [NSString stringWithFormat:
            @"GET /?token=%@ HTTP/1.1\r\nHost: 127.0.0.1:%@\r\n"
             "Connection: close\r\n\r\n", kWebToken, kPort];
        const char *bytes = req.UTF8String;
        size_t total = strlen(bytes), sent = 0;
        while (sent < total) {
            ssize_t n = send(sock, bytes + sent, total - sent, 0);
            if (n <= 0) break;
            sent += (size_t)n;
        }
        if (sent == total) {
            char buf[256];
            ssize_t n = recv(sock, buf, sizeof(buf) - 1, 0);
            if (n > 0) {
                buf[n] = '\0';
                // 解析 "HTTP/1.1 200 OK" 里的状态码
                int code = 0;
                if (sscanf(buf, "HTTP/%*d.%*d %d", &code) == 1) {
                    status = (NSInteger)code;
                }
            }
        }
    }
    close(sock);
    return status;
}

#pragma mark - 键盘避让容器

/// 把 Gecko 的视图控制器包一层，让页面能跟着键盘收缩。
///
/// ## 为什么需要
///
/// Gecko 的 engineView 是自己铺满整个视图控制器的，iOS **不会**给它做
/// 键盘避让 —— WKWebView 有系统级处理（自动把聚焦的输入框滚进可视区），
/// Gecko 没有。所以键盘一弹出来就把页面底部的输入框整个盖住，
/// 用户看不见自己在打什么。
///
/// ## 做法
///
/// 把 Gecko 的 VC 作为**子控制器**塞进这个容器，键盘出现时把子视图
/// 高度裁掉被遮挡的部分。页面 viewport 变矮，`position: fixed; bottom: 0`
/// 的输入框自然被顶上来 —— 不需要改前端任何东西。
///
/// ## 踩过的坑（别改回去）
///
/// · **不能用 `additionalSafeAreaInsets`**：Gecko 的视图不一定读 safe area，
///   设了也不动。
/// · **不能改容器自己的 frame**：它由 presentation controller 管，
///   下一次 layout 就被改回全屏。
/// · **键盘高度不能用 bounds 高度算**：iPad 上键盘可能是浮动/分屏的，
///   必须用 `UIKeyboardFrameEndUserInfoKey` 转成本视图坐标系再求交集。
/// · **必须处理“键盘在屏幕外”的那一帧**：收起动画的最后一帧
///   `frameEnd` 仍在屏幕下方，直接用会算出一个负的或错误的 inset。
@interface DSHKeyboardContainerVC : UIViewController
/// 被包裹的 Gecko 视图控制器。
@property (nonatomic, strong) UIViewController *content;
@end

@implementation DSHKeyboardContainerVC {
    /// 键盘遮挡的高度（0 表示没有键盘）。只在子视图布局时用。
    CGFloat _keyboardInset;
    /// 已经应用过的网页背景色（hex）。避免重复设置触发无谓动画。
    NSString *_lastBgHex;
    /// 轮询网页背景色的定时器。
    NSTimer *_bgTimer;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    // 初值用深色（和 dsh 默认主题接近）。真正的颜色由
    // -syncPageBackground 从网页上报的值里取 —— 键盘弹起后下方露出来的
    // 就是这块，写死成黑的话 dsh 是白底时会露出一条黑边。
    self.view.backgroundColor = [UIColor colorWithRed:0.043 green:0.055 blue:0.078 alpha:1.0];

    if (self.content != nil) {
        [self addChildViewController:self.content];
        UIView *cv = self.content.view;
        // 我们用**直接设 frame** 的方式控制高度（不是约束）。
        // 如果 Gecko 内部把自己的 root view 的
        // translatesAutoresizingMaskIntoConstraints 关掉了，
        // 设 frame 会被 Auto Layout 忽略甚至报冲突，所以强制打开。
        cv.translatesAutoresizingMaskIntoConstraints = YES;
        // 不设 autoresizingMask —— 高度由我们自己在 layout 里算，
        // 两者同时生效会互相打架。
        cv.autoresizingMask = UIViewAutoresizingNone;
        cv.frame = self.view.bounds;
        [self.view addSubview:cv];
        [self.content didMoveToParentViewController:self];
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self
           selector:@selector(keyboardWillChangeFrame:)
               name:UIKeyboardWillChangeFrameNotification
             object:nil];
    [nc addObserver:self
           selector:@selector(keyboardWillHide:)
               name:UIKeyboardWillHideNotification
             object:nil];
    // 兜底：某些情况下（网页里的输入框失去焦点时由引擎内部收起键盘）
    // 只收到 DidHide 而收不到 WillHide，导致 _keyboardInset 一直是旧值
    // → 键盘已经降下去了，底部那条黑边却还在。这里再挂一个 DidHide。
    [nc addObserver:self
           selector:@selector(keyboardDidHide:)
               name:UIKeyboardDidHideNotification
             object:nil];

    // 每 0.5 秒同步一次网页背景色（跨进程只能轮询，见 syncPageBackground）
    _bgTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                target:self
                                              selector:@selector(syncPageBackground)
                                              userInfo:nil
                                               repeats:YES];
    // 让定时器在滚动等 RunLoop 模式下也走，否则页面滚动时颜色不更新
    [[NSRunLoop mainRunLoop] addTimer:_bgTimer forMode:NSRunLoopCommonModes];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [_bgTimer invalidate];
    _bgTimer = nil;
}

/// 从网页上报的值里同步背景色。
///
/// 通道：注入的 JS 给隐藏 iframe 设 `dshbg://<hex>`，Gecko 侧的
/// GSHShellViewController 在子框架导航回调里拦下，写进共享
/// UserDefaults（键 `dsh.page.background`）。主程序和 appex 是两个进程，
/// 静态变量跨不过去，UserDefaults 在同一个 App 容器里是共享的。
///
/// 为什么用轮询而不是通知：UserDefaults 的跨进程变更通知在 iOS 上
/// 不可靠（KVO 只在同进程内触发），而这里只是每 0.5 秒读一个短字符串，
/// 开销可以忽略。
- (void)syncPageBackground {
    NSString *hex = [[NSUserDefaults standardUserDefaults]
                     stringForKey:@"dsh.page.background"];
    if (hex.length != 6) return;
    if ([hex isEqualToString:_lastBgHex]) return;

    unsigned int v = 0;
    if (![[NSScanner scannerWithString:hex] scanHexInt:&v]) return;

    _lastBgHex = [hex copy];
    UIColor *c = [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                                 green:((v >> 8) & 0xFF) / 255.0
                                  blue:(v & 0xFF) / 255.0
                                 alpha:1.0];
    // 动画过渡，避免主题切换时闪一下
    [UIView animateWithDuration:0.2 animations:^{
        self.view.backgroundColor = c;
    }];
}

/// 按当前 _keyboardInset 摆放子视图。旋转后也要重算，所以放在 layout 里。
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self applyContentFrame];
}

- (void)applyContentFrame {
    if (self.content == nil) return;
    CGRect b = self.view.bounds;
    CGFloat h = b.size.height - _keyboardInset;
    if (h < 0) h = 0;
    self.content.view.frame = CGRectMake(0, 0, b.size.width, h);
}

/// 键盘出现 / 尺寸变化。
- (void)keyboardWillChangeFrame:(NSNotification *)note {
    NSDictionary *info = note.userInfo;
    CGRect endInScreen = [info[UIKeyboardFrameEndUserInfoKey] CGRectValue];

    // 转成本视图坐标系。转完可能是负的（键盘在下方屏幕外）。
    CGRect endLocal = [self.view convertRect:endInScreen fromView:nil];

    CGFloat viewBottom = CGRectGetMaxY(self.view.bounds);
    CGFloat overlap = viewBottom - CGRectGetMinY(endLocal);
    // 键盘整体在视图下方 → 没有遮挡（收起动画的最后一帧就是这种）
    if (CGRectGetMinY(endLocal) >= viewBottom) overlap = 0;
    if (overlap < 0) overlap = 0;
    if (overlap > self.view.bounds.size.height) overlap = self.view.bounds.size.height;

    _keyboardInset = overlap;
    [self animateLayoutWithInfo:info];
}

/// 键盘收起（系统通知）。
- (void)keyboardWillHide:(NSNotification *)note {
    _keyboardInset = 0;
    [self animateLayoutWithInfo:note.userInfo];
}

/// 键盘收起兜底。
///
/// 为什么需要：用户按 Enter 发送消息时，键盘是由网页里的输入框失焦
/// 触发的，有些路径只会发 DidHide 不发 WillHide。之前只监听 WillHide，
/// 于是 _keyboardInset 停在旧值 —— 表现就是「键盘降下去了，底部那条
/// 黑边还在」。
///
/// 这里不做动画、直接归零并立刻重排：如果 WillHide 已经处理过，
/// 这次是空操作；如果没处理过，这就是最后一道保险。
- (void)keyboardDidHide:(NSNotification *)note {
    if (_keyboardInset == 0) return;
    _keyboardInset = 0;
    [self applyContentFrame];
}

/// 用系统给的时长和曲线做动画，视觉上和键盘同步。
- (void)animateLayoutWithInfo:(NSDictionary *)info {
    NSTimeInterval dur = [info[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    if (dur <= 0) dur = 0.25;
    NSInteger curve = [info[UIKeyboardAnimationCurveUserInfoKey] integerValue];

    [UIView animateWithDuration:dur
                          delay:0
                        options:(UIViewAnimationOptions)(curve << 16)
                     animations:^{
        [self applyContentFrame];
    } completion:nil];
}

@end

#pragma mark - Root VC：一个 status label + 起内核 + 交给 Gecko 渲染

@interface DSHRootVC : UIViewController
@property (nonatomic, strong) UILabel *status;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, assign) NSInteger tries;
@property (nonatomic, assign) BOOL starting;
/// 真的在 kill + 重新 spawn 内核（不是 starting 那个 3 秒防重入锁）。
/// poll 只认这个 —— 复用已有内核时必须立刻开始探测。
@property (nonatomic, assign) BOOL restartingKernel;
// 已经呈现过渲染视图 —— 防止 poll 继续跑导致重复 present
@property (nonatomic, assign) BOOL presented;
// 复用了旧内核但探测一直失败时，强制重开一次（只做一次，避免死循环）
@property (nonatomic, assign) BOOL retriedKernel;
// 诊断用：spawn 的结果，失败时直接显示到屏幕上
@property (nonatomic, assign) int spawnRC;
@property (nonatomic, assign) pid_t spawnPID;
@property (nonatomic, copy)   NSString *nodePathUsed;
/// 从后台回到前台时的恢复：重新探测内核、必要时重建 Gecko 视图。
/// 没有它的话，App 回前台时 poll 会因为 presented==YES 直接返回，
/// 界面停在一个不再刷新的旧视图上（看起来像「内核没起来」）。
- (void)handleBecameActive;
/// handleBecameActive 的「拿到探测结果之后」部分（探测在后台线程做）。
- (void)handleBecameActiveWithCode:(NSInteger)code;
/// poll 的「拿到探测结果之后」部分（探测在后台线程做）。
- (void)pollWithCode:(NSInteger)code;
/// shell 自检：不只是「文件可执行」，而是真跑一次 `-c 'echo ok'`。
/// 真机上 bash 可能文件在、权限对，但动态库缺失一跑就 SIGSEGV。
- (BOOL)shellIsUsable:(NSString *)path;
- (NSString *)detectedShell;
- (NSString *)detectedPs;
- (NSString *)systemLanguage;
/// 把随包分发、但被删掉的文档（AGENTS.md / cordis.patch.yml）补回去。
- (void)restoreShippedFiles;
/// 是否已有一次探测在路上。异步化之后必须防重入：
/// 探测最坏 1.2 秒，而 poll 每 1.5 秒递归一次，两者会重叠 ——
/// 重叠会导致 tries 重复自增、探测风暴，日志也会乱。
@property (nonatomic, assign) BOOL probing;
@end

@implementation DSHRootVC

/// 上次记住的网页背景色（没有就用深色默认值）。
///
/// 供根视图和键盘容器共用 —— 两处颜色必须一致，否则键盘弹起/页面转场时
/// 会看到明显的色块跳变。
+ (UIColor *)rememberedPageBackground {
    NSString *hex = [[NSUserDefaults standardUserDefaults]
                     stringForKey:@"dsh.page.background"];
    unsigned int v = 0;
    if (hex.length == 6 &&
        [[NSScanner scannerWithString:hex] scanHexInt:&v]) {
        return [UIColor colorWithRed:((v >> 16) & 0xFF) / 255.0
                               green:((v >> 8) & 0xFF) / 255.0
                                blue:(v & 0xFF) / 255.0
                               alpha:1.0];
    }
    return [UIColor colorWithRed:0.043 green:0.055 blue:0.078 alpha:1.0];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    DSHResetLog();
    // 和网页背景色保持一致。首次启动还没有上报值时用深色默认值；
    // 之后每次启动沿用上次记住的颜色，避免「白底 dsh + 黑背景 App」
    // 在启动瞬间闪一下。
    self.view.backgroundColor = [DSHRootVC rememberedPageBackground];

    UIDevice *dev = [UIDevice currentDevice];
    DSHLog(@"========== 本次启动 ==========");
    DSHLog(@"Gecko 外壳 | iOS %@ / %@ | build %@",
           dev.systemVersion, dev.model,
           [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"?");

    // 记录这个包内嵌的是哪个 embed-kit —— 出问题时能直接对上
    // gecko-shell 的 commit，不用再猜「是不是 kit 版本不对」。
    NSString *kitShaPath = [[[NSBundle mainBundle] bundlePath]
                            stringByAppendingPathComponent:@"gecko-kit.sha"];
    NSString *kitSha = [NSString stringWithContentsOfFile:kitShaPath
                                                 encoding:NSUTF8StringEncoding
                                                    error:NULL];
    kitSha = [kitSha stringByTrimmingCharactersInSet:
              [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    DSHLog(@"Gecko 嵌入包来源: %@", kitSha.length > 0 ? kitSha : @"(未记录)");

    // 每次启动都探一遍 node 路径 —— 用来判定「App 能不能 exec bundle 外」。
    // 放后台队列：探针要真的 spawn 进程，放主线程会卡启动。
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [self probeNodePaths];
    });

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

    // 前后台恢复统一走 scene 生命周期（sceneDidBecomeActive →
    // handleBecameActive）。
    //
    // 这里原本还有一份 UIApplicationWillEnterForegroundNotification
    // 的监听，和 scene 那套**重复**了：两者在启动时都会触发，
    // 于是启动瞬间就「回到前台」→ 探测到 200 → 重建视图，
    // 同时 startKernel 又设了 restartingKernel，两边互相打架。
    // 真机日志（rc17）里那一秒：
    //     8:07:51 清理旧内核并启动 1.0.0-rc17
    //     8:07:51 scene 进入活跃状态
    //     8:07:51 回到前台，检查内核与渲染视图
    //     8:07:51 前台探测 → HTTP 200
    //     8:07:51 内核正常，重建 Gecko 视图
    //     8:07:51 探测跳过：内核正在重启      ← 自己和自己冲突
    // 删掉通知版，只留 scene 版。

    [self startKernel];
}

#pragma mark 起内核

- (nullable NSString *)installedVersion {
    NSString *p = [kInstall stringByAppendingPathComponent:@"VERSION"];
    NSString *v = [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL];
    v = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return v.length > 0 ? v : nil;
}

/// 把随包分发、但可能被删掉的文档补回去。
///
/// ## 为什么需要
///
/// `data/AGENTS.md` 是 agent 的行为准则 —— 里面写着这台设备的真实情况：
/// apt 可用、Python 是选装、沙箱是关的、内核怎么重启、导出工具怎么用。
/// 没有它，agent 会按通用假设行动，在这台设备上很容易踩坑。
///
/// 而它会被删掉：用户清理 `data/`、agent 自己 `rm`、导入数据时被覆盖。
/// 用户反馈「老是缺失」，所以每次起内核前检查一次。
///
/// ## 只补缺失，不覆盖
///
/// 已经有内容就不动 —— 升级时同步新版本是 postinst 的事（它每次都覆盖）。
/// 这里只兜底「文件没了」这种情况。
///
/// `cordis.patch.yml` 同理：它是插件配置，用户可能加过自己的条目，
/// 所以只有文件不存在时才补。
- (void)restoreShippedFiles {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dataDir = [kDataRoot stringByAppendingPathComponent:@"data"];

    // @[ 模板文件名, 目标文件名 ]
    NSArray<NSArray<NSString *> *> *pairs = @[
        @[ @"AGENTS.md.template",        @"AGENTS.md" ],
        @[ @"cordis.patch.yml.template", @"cordis.patch.yml" ],
    ];

    for (NSArray<NSString *> *pair in pairs) {
        NSString *tpl  = [kInstall stringByAppendingPathComponent:pair[0]];
        NSString *dest = [dataDir stringByAppendingPathComponent:pair[1]];

        if (![fm fileExistsAtPath:tpl]) {
            DSHLog(@"[自愈] 没有模板 %@，跳过", pair[0]);
            continue;
        }

        // 已存在且非空 → 不动
        NSDictionary *attr = [fm attributesOfItemAtPath:dest error:NULL];
        if (attr != nil && [attr fileSize] > 0) continue;

        [fm createDirectoryAtPath:dataDir
       withIntermediateDirectories:YES
                        attributes:nil
                             error:NULL];
        [fm removeItemAtPath:dest error:NULL];

        NSError *err = nil;
        if ([fm copyItemAtPath:tpl toPath:dest error:&err]) {
            DSHLog(@"[自愈] 已恢复 %@", pair[1]);
        } else {
            DSHLog(@"[自愈] 恢复 %@ 失败: %@", pair[1],
                   err.localizedDescription ?: @"?");
        }
    }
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
    self.restartingKernel = YES;
    // 兜底：万一 spawn 卡住不返回，20 秒后强制解除封锁，
    // 让 poll 继续（至少能把诊断信息显示出来，而不是永远转圈）
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (self.restartingKernel) {
            DSHLog(@"⚠ 内核重启超过 20 秒仍未完成，强制解除探测封锁");
            self.restartingKernel = NO;
        }
    });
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
        // 先不带 --jitless：下面会先试 JIT，失败再回退。
        NSMutableArray *args = [NSMutableArray arrayWithArray:@[ @"--require", shim ]];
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
            @"config", @"data", @"logs",
            // 工作区根 + 一个默认工作区：用户删掉后下次启动会自动重建。
            // （工作区/配置本来就通过 DSH_* 变量指到这里，HOME 不用动。）
            @"workspaces", @"workspaces/default",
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

        // 自愈：随包分发、但被删掉的文档补回去。
        // 放在 spawn 之前 —— 内核启动时就要读 AGENTS.md。
        [self restoreShippedFiles];

        NSString *logPath = [kDataRoot stringByAppendingPathComponent:@"logs/app-spawn.log"];
        NSDictionary *env = [self kernelEnv];
        pid_t pid = 0;
        int rc = 0;
        BOOL jitUsed = NO;

        // ── 1. 先试 JIT ──────────────────────────────────────────────
        //
        // iOS 强制 W^X：不带 CS_DEBUGGED 的进程一碰 JIT 页就 SIGBUS。
        // 越狱只提供**按进程**授权的接口，而且必须在 V8 初始化之前授权，
        // 所以流程是：START_SUSPENDED 建进程 → 授权 → SIGCONT。
        //
        // 授权失败、或者起来就死 → 安全回退 --jitless。
        // 回退路径和以前完全一样，所以最坏情况不会比之前差。
        // 试过失败就记一笔，以后不再试 —— 否则每次启动都要多等 1.5 秒
        // 再失败一遍。想重新试：删掉这个文件再启动。
        NSString *jitMark = [kDataRoot stringByAppendingPathComponent:
                             @"cache/jit-unsupported"];
        BOOL skipJIT = [[NSFileManager defaultManager] fileExistsAtPath:jitMark];
        if (skipJIT) {
            DSHLog(@"[dsh-jit] 之前试过 JIT 失败（删 %@ 可重试），本次直接用 --jitless",
                   jitMark);
        }

        if (!skipJIT) {
            rc = [DSHShell spawnDetached:node args:args logPath:logPath
                                     env:env suspended:YES pid:&pid];
            if (rc == 0 && pid > 0) {
                BOOL jitOK = [DSHJIT enableForPid:pid];
                DSHLog(@"[dsh-jit] 为内核 pid=%d 请求 JIT → %@",
                       pid, jitOK ? @"成功" : @"失败");
                if (!jitOK) {
                    // 还没 resume，直接杀掉，不会执行到 V8
                    kill(pid, SIGKILL);
                    waitpid(pid, NULL, 0);
                    pid = 0;
                    [@"" writeToFile:jitMark atomically:NO
                          encoding:NSUTF8StringEncoding error:NULL];
                } else {
                    kill(pid, SIGCONT);
                    // 等 1.5 秒看它死没死。V8 初始化在最开始，
                    // JIT 不可用会立刻崩（SIGBUS），不需要等太久。
                    BOOL alive = YES;
                    for (int i = 0; i < 15; i++) {
                        usleep(100 * 1000);
                        if (waitpid(pid, NULL, WNOHANG) == pid) { alive = NO; break; }
                    }
                    if (alive) {
                        jitUsed = YES;
                    } else {
                        DSHLog(@"[dsh-jit] JIT 模式下进程立刻退出（多半是 SIGBUS）"
                                " → 回退 --jitless");
                        pid = 0;
                        [@"" writeToFile:jitMark atomically:NO
                              encoding:NSUTF8StringEncoding error:NULL];
                    }
                }
            }
        }

        // ── 2. 回退 --jitless ────────────────────────────────────────
        if (pid <= 0) {
            NSMutableArray *fb = [NSMutableArray arrayWithObject:@"--jitless"];
            [fb addObjectsFromArray:args];
            pid = 0;
            rc = [DSHShell spawnDetached:node args:fb logPath:logPath
                                     env:env suspended:NO pid:&pid];
            jitUsed = NO;
        }

        DSHLog(@"spawn node rc=%d pid=%d jit=%@", rc, pid, jitUsed ? @"是" : @"否");
        dispatch_async(dispatch_get_main_queue(), ^{
            self.spawnRC = rc;
            self.spawnPID = pid;
            self.nodePathUsed = node;
        });
        if (rc == 0 && pid > 0) {
            [DSHProc rememberSpawnedPid:pid];
            [DSHProc writeKernelPid:pid version:[self installedVersion]];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            // 新内核已经起来了（或失败了），解除封锁再探测
            self.restartingKernel = NO;
            [self poll];
        });
    });
}

/// 诊断：逐个探测 node 候选路径，把「文件属性 + 真实 spawn 结果」记进日志。
///
/// 为什么需要：历史记录里写着「App 只能 exec bundle 内的二进制」
/// （commit 530828e：access 成功但 posix_spawn 一律 ENOENT），
/// 但 detectedShell 又实测能 spawn /var/jb/usr/bin/bash —— 而且现象是
/// 子进程 SIGSEGV(139) 而不是 spawn 失败，说明进程确实被创建了。
/// 两条记录矛盾，靠猜没用。
///
/// 这个探针对每个候选路径真的跑一次 `--version`，记下
/// access / isExecutable / spawn 返回码 / 输出首行。
/// 一次启动就能定论「App 到底能不能 exec bundle 外的东西」——
/// 如果能，node 就可以挪出 bundle，两个包彻底解耦。
///
/// 探针失败不影响任何东西：全部走 run: 的超时路径，结果只进日志。
- (void)probeNodePaths {
    NSString *bundled = [[[NSBundle mainBundle] bundlePath]
                         stringByAppendingPathComponent:@"runtime/node"];
    NSArray<NSString *> *candidates = @[
        bundled,                                        // 当前布局
        @"/var/jb/usr/lib/dsh-node/bin/node",           // 中立路径（候选新布局）
        @"/var/jb/usr/bin/node",                        // PATH 上的 wrapper
        [kInstall stringByAppendingPathComponent:@"bin/node"],  // 历史路径
    ];

    DSHLog(@"---- node 路径探测 ----");
    for (NSString *p in candidates) {
        BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:p];
        if (!exists) {
            DSHLog(@"  %@: 不存在", p);
            continue;
        }
        BOOL isx = [[NSFileManager defaultManager] isExecutableFileAtPath:p];
        int acc = access(p.fileSystemRepresentation, X_OK);
        // 真跑一次。spawn 失败时 run: 会返回
        // 「posix_spawn 失败 (2): No such file or directory」这种字符串，
        // 正好把 errno 一起带出来。
        NSString *out = [DSHShell run:p args:@[@"--version"] timeout:4];
        NSString *first = [[out componentsSeparatedByCharactersInSet:
                            [NSCharacterSet newlineCharacterSet]] firstObject] ?: @"";
        if (first.length > 80) first = [[first substringToIndex:80] stringByAppendingString:@"…"];
        DSHLog(@"  %@: exists=%d exec=%d access=%d spawn=「%@」",
               p, exists, isx, acc, first);
    }
    DSHLog(@"---- 探测结束 ----");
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
        // HOME 保持 /var/mobile —— 系统的常规 home 该在哪就在哪。
        // 工作区、配置、缓存、日志都已经通过下面几个变量指到 Media 了，
        // 不需要动 HOME。动它会牵连 git/ssh 等一堆按 ~ 找配置的东西，
        // 将来出问题很难查。
        @"HOME": @"/var/mobile",
        @"PATH": @"/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin",
        @"NODE_PATH": [kInstall stringByAppendingPathComponent:@"node_modules"],
        @"DSH_NODE": [self nodePath] ?: [kInstall stringByAppendingPathComponent:@"bin/node"],
        @"DSH_ROOT": kDataRoot,
        @"DSH_HOME": [kDataRoot stringByAppendingPathComponent:@"data"],
        @"DSH_CONFIG_DIR": [kDataRoot stringByAppendingPathComponent:@"config"],
        // 终端 / 登录 shell 用的解释器（见下面 detectedShell 的注释）
        @"SHELL": [self detectedShell],
        @"DSH_SHELL": [self detectedShell],
        // ps 的绝对路径。dsh 的 MacProcessInspector 把 ps 写死在 /bin/ps，
        // iOS 上通常不存在（procps 在 /var/jb/usr/bin/ps），
        // 失败后终端会静默降级：前台进程组解析不出来、活动状态永远 unknown。
        @"PS": [self detectedPs],
        // 系统语言（zh / en / ...）。Gecko 在 iOS 上把 navigator.languages
        // 报成 en-US，前端自己探测必然算出英文 —— 所以由 App 用 NSLocale
        // 读真值，内核在返回 index.html 时注入 __DSH_FORCED_LANG__。
        @"DSH_SYSTEM_LANG": [self systemLanguage],
        // 默认工作区。iOS 没有 osascript，dsh 自己算不出 Documents 目录，
        // 不显式给就会在启动时弹「无法创建默认工作区」。
        @"DSH_DEFAULT_WORKSPACE": [kDataRoot stringByAppendingPathComponent:@"workspaces/default"],
        // 注意：DSH_WORKSPACES_DIR / DSH_LOG_DIR / DSH_CACHE_DIR 目前
        // dsh 那边没有代码读取（全盘搜过），真正生效的是 DSH_HOME。
        // 留着是为了将来上游支持，以及给看代码的人一个明确意图。
        @"DSH_WORKSPACES_DIR": [kDataRoot stringByAppendingPathComponent:@"workspaces"],
        @"DSH_LOG_DIR": [kDataRoot stringByAppendingPathComponent:@"logs"],
        @"DSH_CACHE_DIR": cache,
        // 沙箱模式：workspace-write（不是 danger-full-access）。
        //
        // 背景：dsh 的沙箱靠平台特定的限制链实现（dsh-sandbox-local）：
        //     PLATFORM_CHAINS = {
        //       linux: ["bwrap", "landlock"],
        //       darwin: ["seatbelt"],
        //       win32: ["windows-acl"],
        //     }
        // iOS 的 process.platform 是 "ios"，**不在这张表里** ——
        // 没有可用的链，confine() 会 fail closed。
        //
        // 曾经的做法是设成 danger-full-access 绕过，但那等于把
        // dsh-fs-sandbox 那层**严格**的文件写入检查也一起关掉。
        //
        // 现在换成两层 JS 防护（都不需要内核支持）：
        //   1. dsh-fs-sandbox（dsh 自带，已在 base bundle 启用）
        //      文件工具的写入做包含检查：实时 realpath，防符号链接 TOCTOU，
        //      要求目标落在 writableRoots 之内。这层是可靠的。
        //   2. @local/dsh-sandbox-ios（本移植版新增）
        //      替换 dsh-sandbox-local，让 workspace-write 不再 fail closed；
        //      并对 bash 命令做写入目标检查。这层是**尽力而为**：
        //      静态解析，`sh -c` / 变量拼接 / eval 都能绕过。
        //
        // 分工写在 AGENTS.md 里：文件工具可靠，bash 是防手滑。
        @"DSH_PERMISSION_MODE": @"workspace-write",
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

/// 探测越狱环境下真实可用的 shell。
///
/// iOS 上 /bin/sh、/bin/bash、/bin/zsh 全都不存在（越狱环境的 shell 在
/// /var/jb 下）。dsh 有四处默认值写死了这些路径，其中真正生效的是
/// subprocess-local 的 terminalEnvironment() —— 它读 userInfo().shell，
/// 在 iOS 上就是 /bin/sh，于是终端直接报
///     subprocess-local: command "/bin/sh" is not an executable file
///
/// 这里由 App 探测一次（它有真文件系统权限），把结果经 DSH_SHELL /
/// SHELL 传给内核。补丁侧只做字符串取值，不在 ESM 里用 require 探测
/// （那会导致模块加载失败，比路径错更难查）。
///
/// 顺序有讲究：优先 bash（dsh 终端按 bash 方言起），再 zsh，再 sh/dash。
/// 全部失败时返回 /var/jb/bin/sh，让上层报一条能看懂的路径。
/// 检查一个 shell 二进制是否真的可用（不只是「文件存在且可执行」）。
///
/// 为什么需要：真机上侧拉终端开 bash 直接 SIGSEGV(139)，而 zsh 正常。
/// Procursus 的 bash 5.2 是**动态链接**的（Pre-Depends 里有
/// libreadline8 / libncursesw6 / libiosexc 等），依赖不齐时文件
/// 存在、权限也对，但一跑就崩。
///
/// 所以用 `-c 'echo ok'` 做一次真实自检：只有退出码 0 且输出含 ok
/// 才算可用。这一步不依赖 tty，不会触发交互模式的崩溃路径。
- (BOOL)shellIsUsable:(NSString *)path {
    if (path.length == 0) return NO;
    if (![[NSFileManager defaultManager] isExecutableFileAtPath:path]) return NO;

    // 复用 DSHShell 的 posix_spawn + 管道捕获（iOS 没有 NSTask）。
    // 用 -c 'echo ok' 做真实自检：不依赖 tty，不会触发交互模式
    // 的崩溃路径，但足以发现「动态库缺失」这类问题 ——
    // 那种情况下二进制存在、权限也对，一跑就崩。
    NSString *out = [DSHShell run:path
                             args:@[@"-c", @"echo dsh_shell_ok"]
                          timeout:3];
    BOOL ok = [out containsString:@"dsh_shell_ok"];
    if (!ok) {
        DSHLog(@"[shell] %@ 自检失败，输出: %@", path, out);
    }
    return ok;
}

- (NSString *)detectedShell {
    static NSString *cached = nil;
    if (cached != nil) return cached;

    NSArray<NSString *> *candidates = @[
        @"/var/jb/usr/bin/bash", @"/var/jb/bin/bash",
        @"/var/jb/usr/bin/zsh",  @"/var/jb/bin/zsh",
        @"/var/jb/usr/bin/sh",   @"/var/jb/bin/sh",
        @"/var/jb/usr/bin/dash", @"/var/jb/bin/dash",
        @"/bin/bash", @"/bin/zsh",
        @"/usr/bin/bash", @"/usr/bin/zsh",
    ];
    // 第一轮：只接受**自检通过**的 shell。
    //
    // 为什么不只看 isExecutableFileAtPath：真机上 bash 文件在、权限对，
    // 但一跑就 SIGSEGV(139) —— Procursus 的 bash 5.2 是动态链接的，
    // 缺 libreadline8 之类就崩。只看文件属性会把坏的 bash 选中，
    // 然后终端和 agent 的 bash 工具全废。
    for (NSString *c in candidates) {
        if ([self shellIsUsable:c]) {
            DSHLog(@"探测到可用 shell: %@", c);
            cached = c;
            return cached;
        }
    }

    // 第二轮：自检全失败时，退回「至少存在且可执行」的那个，
    // 保证内核还有个 SHELL 可用（总比空着好）。
    for (NSString *c in candidates) {
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:c]) {
            DSHLog(@"⚠ 没有自检通过的 shell，退回 %@（可能不稳定）", c);
            cached = c;
            return cached;
        }
    }

    DSHLog(@"⚠ 没有探测到可用的 shell，退回 /var/jb/bin/sh");
    cached = @"/var/jb/bin/sh";
    return cached;
}

/// 探测 ps 的绝对路径。
///
/// dsh 的 MacProcessInspector 把 ps 写死在 /bin/ps。iOS 上那个路径
/// 通常不存在 —— 越狱环境的 procps 装在 /var/jb/usr/bin/ps
/// （正好是 kernelEnv PATH 的第一项）。
///
/// 找不到时不会崩：foregroundPgid 有 try/catch 返回 undefined，
/// macProcessTable 的调用方也有 try/catch。但终端会**静默降级** ——
/// 前台进程组永远解析不出来（Ctrl-C / 信号发不出去），
/// 活动状态永远是 "unknown"（忙闲指示失效）。所以还是要探测。
- (NSString *)detectedPs {
    static NSString *cached = nil;
    if (cached != nil) return cached;

    NSArray<NSString *> *candidates = @[
        @"/var/jb/usr/bin/ps", @"/var/jb/bin/ps",
        @"/usr/bin/ps", @"/bin/ps",
        @"/var/jb/usr/local/bin/ps", @"/usr/local/bin/ps",
    ];
    for (NSString *c in candidates) {
        if ([[NSFileManager defaultManager] isExecutableFileAtPath:c]) {
            DSHLog(@"探测到 ps: %@", c);
            cached = c;
            return cached;
        }
    }
    DSHLog(@"⚠ 没有探测到 ps，前台进程组/活动状态会失效");
    cached = @"/bin/ps";
    return cached;
}

/// 读系统首选语言，只取主语言子标签（zh-Hans-CN → zh）。
///
/// 为什么要 App 来读：Gecko 在 iOS 上把 navigator.languages 一律报成
/// en-US（即使 Info.plist 声明了 CFBundleLocalizations），前端自己
/// 探测永远得到英文。NSLocale 拿到的是真实系统设置。
///
/// 只返回 dsh 已注册的语言 id（内置 zh / en，另有 ja/es/fr/de/ru/pt
/// 由插件注册）；认不出就退中文 —— 本产品的默认语言。
- (NSString *)systemLanguage {
    static NSString *cached = nil;
    if (cached != nil) return cached;

    NSString *raw = nil;
    @try {
        // 优先用 App 自身的本地化解析结果，回退到系统首选语言列表
        raw = [[NSBundle mainBundle] preferredLocalizations].firstObject;
        if (raw.length == 0) {
            raw = [NSLocale preferredLanguages].firstObject;
        }
    } @catch (NSException *e) {
        DSHLog(@"⚠ 读系统语言异常: %@", e.reason);
    }

    NSString *primary = @"";
    if (raw.length > 0) {
        primary = [[[raw componentsSeparatedByString:@"-"] firstObject] lowercaseString];
    }
    NSSet *supported = [NSSet setWithArray:@[
        @"zh", @"en", @"ja", @"es", @"fr", @"de", @"ru", @"pt"
    ]];
    if (![supported containsObject:primary]) primary = @"zh";

    DSHLog(@"系统语言: %@ → %@", raw ?: @"(读不到)", primary);
    cached = primary;
    return cached;
}

#pragma mark 等端口 → 交给内嵌 Gecko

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
    if (self.restartingKernel) {
        DSHLog(@"探测跳过：内核正在重启");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self poll]; });
        return;
    }

    // ⚠ 探测放到后台队列。
    //
    // 裸 socket 用 SO_RCVTIMEO 是**阻塞**的：连不上要等 200ms，
    // 连上了但服务端不响应要等 1s。poll 本来跑在主线程（靠
    // dispatch_after 递归），直接在这里探测会卡住 UI —— 每次最多
    // 1.2 秒，而探测是每 1.5 秒一次的循环，等于界面持续掉帧。
    //
    // 之前的 NSURLConnection sendSynchronousRequest 同样在主线程，
    // 但它会被系统在 runloop 里分片处理，不像裸 socket 这样死等。
    // 换成 socket 后必须显式挪到后台。
    //
    // 防重入：异步化之后，探测（最坏 1.2s）和下一次 poll（1.5s 后）
    // 可能重叠。重叠会让 tries 重复自增、并发探测互相打架。
    if (self.probing) {
        DSHLog(@"探测仍在进行，跳过本次");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self poll]; });
        return;
    }
    self.probing = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSInteger probeCode = DSHProbeStatus();
        dispatch_async(dispatch_get_main_queue(), ^{
            self.probing = NO;
            [self pollWithCode:probeCode];
        });
    });
}

/// poll 的「拿到探测结果之后」部分。抽出来是因为探测已经异步了。
- (void)pollWithCode:(NSInteger)code {
    if (self.presented) { return; }
    self.tries += 1;
    DSHLog(@"探测 #%ld → HTTP %ld", (long)self.tries, (long)code);
    if (code >= 200 && code < 400) {
        self.presented = YES;
        // 唯一的渲染路径：内嵌 Gecko（GeckoShell.framework + Reynard Helper.appex）。
        //
        // 曾经的降级链（gsh:// → reynard:// → SFSafariViewController）已删除：
        //   · WKWebView 在本设备根本不可用（手签 App 起不了 WebContent XPC）
        //   · SFSafariViewController 也打不开这个页面（同样依赖 WebKit）
        //   · 外挂 App 的 URL scheme 要求用户额外装东西，已不需要
        // 所以 Gecko 起不来就直接报错，不再往别处降级 —— 降级只会掩盖问题。
        if ([self presentEmbeddedGecko]) {
            // 立刻查一次（渲染进程通常还没起，但能确认 appex 在不在），
            // 3 秒后再查一次（那时该起来了）
            [self checkGeckoChildProcess];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [self checkGeckoChildProcess]; });
            return;
        }
        DSHLog(@"✗✗ 内嵌 Gecko 不可用，且已无其它渲染路径");
        self.status.text = [NSString stringWithFormat:
            @"Gecko 渲染层不可用。\n\n"
             "内核已就绪（HTTP %ld），但 GeckoShell.framework 或\n"
             "GeckoView.framework 加载失败。\n\n"
             "检查 minimal.log 和 gecko.log。", (long)code];
        [self.spinner stopAnimating];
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
/// 从后台回到前台时的恢复。
///
/// 问题：内核是 detached 的，App 退到后台它继续跑；但 Gecko 的渲染视图
/// 会被系统停止渲染 / 回收。回到前台时 `presented` 仍是 YES，
/// `poll` 第一行就 return 了 —— 界面停在一个不再刷新的旧视图上，
/// 表现为「前端关掉了，但后台进程还在」。
///
/// 这里做两件事：
///   1. 重新探测内核是否还活着（HTTP 200）
///   2. 活着就重新加载页面（Gecko 重新走一遍加载，拿最新的会话状态）
///      死了就走正常的启动流程
- (void)handleBecameActive {
    // 什么时候该跳过？
    //
    // 只有一种：**正在启动且还没渲染过**。这时 poll 循环正在跑，
    // 我们插一脚只会和它抢。
    //
    // ⚠ 注意不能只看 starting —— 它只维持 3 秒（startKernel 里的
    // 防重入定时器），而内核真正就绪可能要 20-50 秒（真机日志实测）。
    // 用户在那 3 秒之后切后台再回来，starting 已经是 NO。
    //
    // ⚠ 也不能用「kernelPid > 0」判断「内核活着」—— 内核是 detached 的，
    // pidfile 里的 pid 在它整个生命周期内都有效。如果拿它当「已就绪」，
    // 已渲染的场景会永远跳过恢复，等于没修。
    //
    // 正确判据：还没渲染过（!presented）且正在启动 → 跳过。
    // 已经渲染过 → 一定要走恢复（这正是「回前台画面不刷新」的场景）。
    if (!self.presented && (self.starting || self.restartingKernel)) {
        DSHLog(@"内核正在启动且未渲染，跳过回前台恢复");
        return;
    }
    DSHLog(@"回到前台，检查内核与渲染视图");

    // 探测必须在后台线程 —— 裸 socket 会阻塞最多 1.2 秒，
    // 而 sceneDidBecomeActive 是主线程回调，卡住会触发系统的
    // "scene did not become active in time" 甚至被 watchdog 杀掉。
    if (self.probing) {
        DSHLog(@"探测仍在进行，回前台恢复延后 1 秒");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self handleBecameActive]; });
        return;
    }
    self.probing = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSInteger probeCode = DSHProbeStatus();
        dispatch_async(dispatch_get_main_queue(), ^{
            self.probing = NO;
            [self handleBecameActiveWithCode:probeCode];
        });
    });
}

- (void)handleBecameActiveWithCode:(NSInteger)code {
    DSHLog(@"前台探测 → HTTP %ld", (long)code);

    if (code >= 200 && code < 400) {
        // 内核还活着：重建 Gecko 视图控制器。
        //
        // 为什么是「重建」而不是「reload 当前会话」：
        // GSHShell 只暴露 makeViewControllerWithURL:，没有 reload API。
        // 重建是安全的 —— Gecko 运行时（XRE_main 的主循环）是**进程级**
        // 单例，已经在跑；再建一个 GeckoSession 只是新开一个浏览上下文，
        // 不会重跑 XRE_main，也不会重启 appex。
        DSHLog(@"内核正常，重建 Gecko 视图");
        self.presented = NO;
        [self poll];
        return;
    }

    // 内核不在了：清掉「已呈现」标记，重新走启动流程
    DSHLog(@"内核已不在（HTTP %ld），重新启动", (long)code);
    self.presented = NO;
    self.tries = 0;
    self.retriedKernel = NO;
    self.starting = NO;
    [self.spinner startAnimating];
    self.status.text = @"正在重新启动内核…";
    [self startKernel];
}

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

    // 从后台回来会重建视图。此时已经有一个 modal 在呈现，
    // 直接再 present 会失败（"Attempt to present ... which is already
    // presenting"），于是新视图根本不出现 —— 表现为「界面还是旧的/白的」。
    // 所以先把旧的 dismiss 掉。
    // 包一层键盘避让容器：Gecko 自己不做键盘避让，键盘会盖住输入框。
    // 容器的子视图高度会跟着键盘收缩，页面 viewport 变矮，
    // 底部的输入框就被顶上来了。见 DSHKeyboardContainerVC 的注释。
    DSHKeyboardContainerVC *box = [[DSHKeyboardContainerVC alloc] init];
    box.content = vc;
    box.modalPresentationStyle = UIModalPresentationFullScreen;

    UIViewController *existing = self.presentedViewController;
    if (existing != nil) {
        DSHLog(@"先关闭旧的 Gecko 视图再重建");
        [existing dismissViewControllerAnimated:NO completion:^{
            [self presentViewController:box animated:NO completion:^{
                [self.spinner stopAnimating];
            }];
        }];
        return YES;
    }

    [self presentViewController:box animated:NO completion:^{
        [self.spinner stopAnimating];
    }];
    return YES;
}

/// 用 gecko-shell 打开页面。
///
/// gecko-shell 是我们 fork Reynard 改的纯 Gecko 渲染框架，
/// 注册了 gsh:// scheme。它不碰内核，只负责渲染 URL 并全屏。
/// 内核由本 App 起（见 startKernel），起来后把带 token 的 URL 交给它。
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
    // 从后台回来：内核可能还活着（它是 detached 的），但 Gecko 的渲染
    // 视图可能已经被系统回收 / 停止渲染。
    //
    // 原来的行为：poll 里 `if (self.presented) return;` 直接返回，
    // 于是界面停在一个不再刷新的 Gecko 视图上，看起来像「内核没起来」。
    // 用户描述的「前端关掉（后台进程还在），Gecko 认为内核未启动」
    // 就是这个。
    UIViewController *root = self.window.rootViewController;
    if ([root isKindOfClass:[DSHRootVC class]]) {
        [(DSHRootVC *)root handleBecameActive];
    }
}

- (void)sceneDidEnterBackground:(UIScene *)scene {
    DSHLog(@"scene 进入后台");
    // 后台不主动杀内核 —— 它本来就是 detached 的，用户期望它继续跑
    // （「就在后台保活」）。
}

@end
