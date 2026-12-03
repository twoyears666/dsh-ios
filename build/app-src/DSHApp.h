//
//  DSHApp.h
//  最小外壳：只负责起内核 + 显示网页。
//
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 往 minimal.log 追加一行。
/// DSHLog 是 DSHApp.m 里的 static 函数，别的文件用不了；
/// 但 Gecko 的 JIT 流程在 DSHGecko.m 里，它的输出必须能看到 ——
/// NSLog 只进系统日志，用户拿不到。所以开这个口子。
void DSHAppendLog(NSString *fmt, ...);

@interface DSHAppDelegate : UIResponder <UIApplicationDelegate>
@end

/// 真正的界面入口。
///
/// Gecko 的 app shell 会自己调用
///     UIApplicationMain(1, argv, nil, @"AppShellDelegate")
/// 所以 AppDelegate 是 Gecko 的，不是我们的 —— 不能用它建窗口。
/// 界面必须由 SceneDelegate 提供：iOS 通过 Info.plist 的
/// UIApplicationSceneManifest 直接实例化它，与 delegate class 无关。
@interface DSHSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

NS_ASSUME_NONNULL_END
