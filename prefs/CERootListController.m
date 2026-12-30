#import "CERootListController.h"
#import <UIKit/UIKit.h>
#import <spawn.h>
#import <sys/wait.h>

// jbroot() by libroothide.dylib (weak — degrade gracefully if unavailable)
extern const char *jbroot(const char *path) __attribute__((weak));

// NSDistributedNotificationCenter is private on iOS — declare locally.
@interface NSDistributedNotificationCenter : NSNotificationCenter
+ (instancetype)defaultCenter;
- (void)postNotificationName:(NSString *)name object:(NSString *)object userInfo:(NSDictionary *)info;
@end

@implementation CERootListController

// 0.2.1：任何设置项改动（含系统 PSSwitchCell 开关）都广播刷新通知，
// 让 tweak 不必重启日历也能即时重读偏好。延迟 0.1s 确保 cfprefsd 已落盘。
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [super setPreferenceValue:value specifier:specifier];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[NSDistributedNotificationCenter defaultCenter]
            postNotificationName:@"com.123bnb.calenhance.refresh"
                            object:nil userInfo:nil];
    });
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSBundle *bundle = [NSBundle bundleForClass:[self class]];
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self bundle:bundle];
    }
    return _specifiers;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:@"重启日历"
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(restartCal)];
}

// 重启 MobileCal 让所有偏好（字号/颜色/灰点偏移）立即全量生效
- (void)restartCal {
    const char *killallPath = "/usr/bin/killall";
    if (jbroot) {
        const char *resolved = jbroot("/usr/bin/killall");
        if (resolved) killallPath = resolved;
    }
    char *argv[] = { "killall", "-9", "MobileCal", NULL };
    pid_t pid = -1;
    if (posix_spawn(&pid, killallPath, NULL, NULL, argv, NULL) == 0 && pid > 0) {
        int status = 0;
        waitpid(pid, &status, 0);
    }
}

@end
