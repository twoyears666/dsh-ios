//
//  GSHShell.swift
//  gecko-shell 的可嵌入封装层
//
//  用途：把 Gecko（GeckoView.framework + Reynard Helper.appex）以
//  framework 的形式嵌进 dsh 的 deb App，让 dsh 自己就能渲染 Web UI，
//  不需要另外装一个 TrollStore App 再通过 URL scheme 通信。
//
//  对外只暴露两个入口：
//    · gsh_bootstrap(argc, argv)   —— 在 main() 里调一次，初始化 Gecko 主进程
//    · [GSHShell makeViewControllerWithURL:] —— 拿一个全屏 Gecko 视图控制器
//
//  用法（ObjC 侧）：
//      dlopen("@executable_path/Frameworks/GeckoShell.framework/GeckoShell", RTLD_NOW);
//      gsh_bootstrap(argc, argv);                       // dlsym 得到
//      Class c = NSClassFromString(@"GSHShell");
//      UIViewController *vc = [c performSelector:@selector(makeViewControllerWithURL:)
//                                     withObject:urlString];
//

import UIKit
import GeckoView

// MARK: - C 入口（ObjC 用 dlsym 拿，避免链接期依赖）

/// 初始化 Gecko 主进程运行时。
///
/// 必须在 UIApplicationMain 之前、且只调一次。
/// GeckoRuntime.main 会把 argc/argv 传给 Gecko 的启动逻辑。
@_cdecl("gsh_bootstrap")
public func gsh_bootstrap(_ argc: Int32,
                          _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) {
    guard let argv = argv else { return }
    GSHShell.bootstrapOnce(argc: argc, argv: argv)
}

/// 查询 Gecko 版本，便于日志里确认引擎真的加载了。
@_cdecl("gsh_gecko_version")
public func gsh_gecko_version() -> UnsafePointer<CChar>? {
    // 返回静态字符串，调用方不需要释放
    let v = GeckoRuntime.version
    return (strdup(v) as UnsafeMutablePointer<CChar>?).map { UnsafePointer($0) }
}

// MARK: - ObjC 可见的入口类

@objc(GSHShell)
public final class GSHShell: NSObject {

    private static var bootstrapped = false

    /// 只初始化一次。重复调用是安全的。
    @objc public static func bootstrapOnce(argc: Int32,
                                           argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) {
        guard !bootstrapped else { return }
        bootstrapped = true
        NSLog("[gecko-shell] GeckoRuntime.main 开始，版本 %@", GeckoRuntime.version)
        GeckoRuntime.main(argc: argc, argv: argv)
        NSLog("[gecko-shell] GeckoRuntime.main 返回")
    }

    /// 创建一个全屏的 Gecko 视图控制器。
    @objc(makeViewControllerWithURL:)
    public static func makeViewController(url: String) -> UIViewController {
        GSHShellViewController(urlString: url)
    }
}

// MARK: - 页面背景色回调

/// 网页把自己的实际背景色报上来时调用。
///
/// 为什么需要：iOS 键盘弹起时，App 自己的视图会在下方露出来一块。
/// 那块用的是 App 的背景色，而 dsh 的页面可能是白的 —— 露出来就是
/// 一条突兀的黑边。原生拿不到网页的背景色（Gecko 没暴露 evaluateJS），
/// 所以让网页主动报：注入的 JS 给隐藏 iframe 设 `dshbg://<hex>`，
/// 这里在子框架导航回调里拦下，转成一个 hex 字符串。
///
/// 用 UserDefaults 传：主程序和 appex 是**两个进程**，
/// 静态变量跨不过去；UserDefaults 在同一个 App 容器里是共享的。
@objc(GSHBackgroundColor)
public final class GSHBackgroundColor: NSObject {
    @objc public static let defaultsKey = "dsh.page.background"

    /// 最近一次收到的页面背景色（hex，无 #）。没有则 nil。
    @objc public static var current: String? {
        UserDefaults.standard.string(forKey: defaultsKey)
    }
}

// MARK: - 全屏 Gecko 视图控制器

final class GSHShellViewController: UIViewController,
                                   NavigationDelegate {

    private let urlString: String
    private var session: GeckoSession?

    init(urlString: String) {
        self.urlString = urlString
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        // GeckoSession 的 open() 内部会同步创建 window，
        // 所以紧接着 engineView 就可以拿到了。
        let s = GeckoSession()
        s.open()
        s.setActive(true)
        s.setFocused(true)
        session = s

        guard let engineView = s.engineView else {
            NSLog("[gecko-shell] engineView 为空，无法挂载")
            return
        }
        engineView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(engineView)
        NSLayoutConstraint.activate([
            engineView.topAnchor.constraint(equalTo: view.topAnchor),
            engineView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            engineView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            engineView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        // 挂导航委托：用来拦截 dshbg:// 这个「页面背景色上报」通道
        s.navigationDelegate = self

        NSLog("[gecko-shell] 加载 %@", urlString)
        s.load(urlString)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        session?.setActive(true)
        session?.setFocused(true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        session?.setActive(false)
        session?.setFocused(false)
    }

    // 全屏：不要状态栏，也不要把系统手势挤进来
    override var prefersStatusBarHidden: Bool { true }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { .all }

    // MARK: - NavigationDelegate

    /// 拦截页面背景色上报（`dshbg://<hex>`）。
    ///
    /// 注入的 JS 在隐藏 iframe 上设这个 src，所以它是一次**子框架**导航。
    /// 拦下并拒绝，同时把颜色写进共享 UserDefaults，主程序读它去填
    /// 键盘下方那块区域。
    func onSubframeLoadRequest(session: GeckoSession,
                               request: LoadRequest) async -> AllowOrDeny {
        let uri = request.uri
        guard uri.hasPrefix("dshbg://") else { return .allow }
        let hex = String(uri.dropFirst("dshbg://".count))
        // 只接受 6 位十六进制，避免脏数据被当颜色用
        if hex.count == 6, hex.allSatisfy({ $0.isHexDigit }) {
            if UserDefaults.standard.string(forKey: GSHBackgroundColor.defaultsKey) != hex {
                UserDefaults.standard.set(hex, forKey: GSHBackgroundColor.defaultsKey)
                NSLog("[gecko-shell] 页面背景色 %@", hex)
            }
        }
        return .deny
    }
}
