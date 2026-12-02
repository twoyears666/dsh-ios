//
//  main.m
//
#import <UIKit/UIKit.h>
#import "DSHApp.h"
#import "DSHGecko.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        // Gecko 可用时：
        //   gsh_bootstrap → GeckoRuntime.main → MainProcessInit
        //   → XRE_main（Firefox 的主循环，**不会返回**）
        //   → 内部调 UIApplicationMain(..., @"AppShellDelegate")
        //   → iOS 按 Info.plist 的 scene manifest 实例化 DSHSceneDelegate
        //   → 界面出来
        //
        // 所以这条路径下**不要**自己再调 UIApplicationMain，
        // 否则永远执行不到（之前的版本就是这么被启动看门狗杀掉的）。
        //
        // Gecko 不可用时：bootstrap 返回 NO，我们自己调 UIApplicationMain
        // 走同样的 scene 路径，界面照常出来（只是渲染走 Safari 兜底）。
        if ([DSHGecko bootstrapWithArgc:argc argv:argv]) {
            // 正常情况下 XRE_main 不会返回；能走到这里说明 Gecko 提前退出了
            NSLog(@"[dsh] ⚠ Gecko bootstrap 返回了，转入普通 App 启动");
        }

        return UIApplicationMain(argc, argv, nil,
                                 NSStringFromClass([DSHAppDelegate class]));
    }
}
