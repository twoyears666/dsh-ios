//
//  DSHGecko.h
//  把 GeckoShell.framework（Gecko 渲染层）接进 dsh。
//
//  设计要点：**链接期零依赖**。
//    · framework 用 dlopen 在运行时加载
//    · Swift 侧的类/函数用 dlsym / NSClassFromString 取
//  这样即使 Gecko 没装好、或者扩展起不来，dsh 主程序也能正常启动，
//  只是降级到 Safari 兜底 —— 不会因为一个可选渲染器而整个 App 起不来。
//
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface DSHGecko : NSObject

/// 加载 GeckoShell.framework 并初始化 Gecko 主进程运行时。
/// 必须在 UIApplicationMain 之前调用（Gecko 要拿 argc/argv）。
/// 返回 YES 表示 framework 加载 + 初始化都成功。
+ (BOOL)bootstrapWithArgc:(int)argc argv:(char * _Nullable * _Nullable)argv;

/// Gecko 是否可用（framework 已加载且 GeckoView 在）
+ (BOOL)available;

/// Gecko 引擎版本（不可用时返回 nil）
+ (nullable NSString *)geckoVersion;

/// 创建一个全屏 Gecko 视图控制器加载 url。
/// 不可用时返回 nil。
+ (nullable UIViewController *)makeViewControllerWithURL:(NSString *)url;

@end

NS_ASSUME_NONNULL_END
