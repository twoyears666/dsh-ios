//
//  DSHApp.h
//  最小外壳：只负责起内核 + 显示网页。
//
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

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
