//
//  main.m
//
#import <UIKit/UIKit.h>
#import "DSHApp.h"
#import "DSHGecko.h"

int main(int argc, char *argv[]) {
    @autoreleasepool {
        // 必须在 UIApplicationMain 之前初始化 Gecko 主进程运行时
        // （Gecko 要拿 argc/argv）。没装 Gecko 时这一步安全失败，
        // dsh 会降级到 Safari 兜底。
        [DSHGecko bootstrapWithArgc:argc argv:argv];

        return UIApplicationMain(argc, argv, nil, NSStringFromClass([DSHAppDelegate class]));
    }
}
