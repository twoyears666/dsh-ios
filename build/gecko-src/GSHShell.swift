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

// MARK: - 全屏 Gecko 视图控制器

final class GSHShellViewController: UIViewController {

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
}
