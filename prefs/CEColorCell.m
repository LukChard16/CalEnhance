#import "CEColorCell.h"
#import <UIKit/UIKit.h>
#import <Preferences/PSSpecifier.h>

@interface NSDistributedNotificationCenter : NSNotificationCenter
+ (instancetype)defaultCenter;
- (void)postNotificationName:(NSString *)name object:(NSString *)object userInfo:(NSDictionary *)info;
@end

static NSString *CEColorRead(id key, NSString *def) {
    if (!key) return def;
    CFStringRef k = (__bridge CFStringRef)key;
    CFStringRef d = CFSTR("com.123bnb.calenhance");
    CFPropertyListRef v = CFPreferencesCopyAppValue(k, d);
    NSString *s = v ? CFBridgingRelease(v) : nil;
    return [s isKindOfClass:[NSString class]] ? s : def;
}
static void CEColorWrite(id key, NSString *value) {
    if (!key) return;
    CFStringRef k = (__bridge CFStringRef)key;
    CFStringRef d = CFSTR("com.123bnb.calenhance");
    CFPreferencesSetAppValue(k, (__bridge CFPropertyListRef)value, d);
    CFPreferencesAppSynchronize(d);
    [[NSDistributedNotificationCenter defaultCenter]
        postNotificationName:@"com.123bnb.calenhance.refresh" object:nil userInfo:nil];
}

static NSDictionary *CEColorMap(void) {
    return @{
        @"red":@"红", @"orange":@"橙", @"yellow":@"黄", @"green":@"绿",
        @"cyan":@"青", @"blue":@"蓝", @"purple":@"紫", @"pink":@"粉",
        @"white":@"白", @"black":@"黑", @"gray":@"灰", @"secondary":@"次要",
    };
}

@implementation CEColorCell {
    NSString *_prefKey;
    NSString *_defaultName;
    UIView *_swatch;
    UILabel *_valueLabel;
    UIButton *_tapButton;
}

- (instancetype)initWithStyle:(UITableViewCellStyle)style
              reuseIdentifier:(NSString *)reuseIdentifier
                    specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier specifier:specifier];
    if (self) {
        // 关键：key 与 default 都从初始化「参数 specifier」读取并缓存。
        // 绝不能在 refreshDisplay 里读 self.specifier —— init 阶段该属性尚未
        // 就绪，会返回 nil，从而三个格子全部回退到写死的 "red"（全红 bug 根因）。
        id keyObj = [specifier propertyForKey:@"key"];
        _prefKey = [keyObj isKindOfClass:[NSString class]] ? keyObj : nil;
        id defObj = [specifier propertyForKey:@"default"];
        _defaultName = [defObj isKindOfClass:[NSString class]] ? defObj : @"red";

        // 关键修复：隐藏 PSTableCell 自带的详情文字，否则会显示偏好原值
        // （red/green/secondary）并与我们的自定义色块重叠。
        self.detailTextLabel.text = nil;
        self.detailTextLabel.hidden = YES;
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        _swatch = [[UIView alloc] init];
        _swatch.layer.cornerRadius = 5.0;
        _swatch.layer.borderWidth = 0.5;
        _swatch.layer.borderColor = [UIColor systemGray3Color].CGColor;
        _swatch.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:_swatch];

        _valueLabel = [[UILabel alloc] init];
        _valueLabel.font = [UIFont systemFontOfSize:13];
        _valueLabel.textColor = [UIColor secondaryLabelColor];
        _valueLabel.textAlignment = NSTextAlignmentRight;
        _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
        [self.contentView addSubview:_valueLabel];

        // 透明按钮覆盖整行捕获点击（specifier cell 不响应 setSelected:animated:）
        _tapButton = [UIButton buttonWithType:UIButtonTypeCustom];
        _tapButton.translatesAutoresizingMaskIntoConstraints = NO;
        [_tapButton addTarget:self action:@selector(showPicker)
             forControlEvents:UIControlEventTouchUpInside];
        [self.contentView addSubview:_tapButton];

        [NSLayoutConstraint activateConstraints:@[
            [_swatch.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-34],
            [_swatch.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_swatch.widthAnchor constraintEqualToConstant:18],
            [_swatch.heightAnchor constraintEqualToConstant:18],
            [_valueLabel.trailingAnchor constraintEqualToAnchor:_swatch.leadingAnchor constant:-8],
            [_valueLabel.centerYAnchor constraintEqualToAnchor:self.contentView.centerYAnchor],
            [_valueLabel.widthAnchor constraintGreaterThanOrEqualToConstant:44],
            [_tapButton.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor],
            [_tapButton.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor],
            [_tapButton.topAnchor constraintEqualToAnchor:self.contentView.topAnchor],
            [_tapButton.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor],
        ]];
        [self refreshDisplay];
    }
    return self;
}

- (UIColor *)colorForName:(NSString *)name {
    if ([name isEqualToString:@"red"])       return [UIColor systemRedColor];
    if ([name isEqualToString:@"orange"])    return [UIColor systemOrangeColor];
    if ([name isEqualToString:@"yellow"])    return [UIColor systemYellowColor];
    if ([name isEqualToString:@"green"])     return [UIColor systemGreenColor];
    if ([name isEqualToString:@"cyan"])      return [UIColor systemCyanColor];
    if ([name isEqualToString:@"blue"])      return [UIColor systemBlueColor];
    if ([name isEqualToString:@"purple"])    return [UIColor systemPurpleColor];
    if ([name isEqualToString:@"pink"])      return [UIColor systemPinkColor];
    if ([name isEqualToString:@"white"])     return [UIColor whiteColor];
    if ([name isEqualToString:@"black"])     return [UIColor blackColor];
    if ([name isEqualToString:@"gray"])      return [UIColor systemGrayColor];
    if ([name isEqualToString:@"secondary"]) return [UIColor secondaryLabelColor];
    return [UIColor systemRedColor];
}

// 复用/系统重设 specifier 时，重新读取 key 与 default 并刷新，
// 保证每个格子始终绑定自己的偏好项与自己的默认值。
- (void)setSpecifier:(PSSpecifier *)specifier {
    [super setSpecifier:specifier];
    if (!specifier) return;
    id keyObj = [specifier propertyForKey:@"key"];
    if ([keyObj isKindOfClass:[NSString class]]) _prefKey = keyObj;
    id defObj = [specifier propertyForKey:@"default"];
    _defaultName = [defObj isKindOfClass:[NSString class]] ? defObj : @"red";
    if (_swatch) [self refreshDisplay];
}

- (void)refreshDisplay {
    NSString *fallback = _defaultName.length ? _defaultName : @"red";
    NSString *cur = CEColorRead(_prefKey, fallback);
    // 兜底：读到的值必须在色板内，否则回退到本格子的默认值（绝不串成红色）。
    if (!CEColorMap()[cur]) cur = fallback;
    _swatch.backgroundColor = [self colorForName:cur];
    _valueLabel.text = CEColorMap()[cur] ?: cur;
}

// 找到承载设置页的导航控制器用于弹出选择器
- (UIViewController *)hostViewController {
    UIResponder *r = self.nextResponder;
    while (r) {
        if ([r isKindOfClass:[UIViewController class]]) return (UIViewController *)r;
        r = r.nextResponder;
    }
    UIViewController *vc = self.window.rootViewController;
    while (vc.presentedViewController) vc = vc.presentedViewController;
    return vc;
}

- (void)showPicker {
    NSArray *keys = @[@"red",@"orange",@"yellow",@"green",@"cyan",@"blue",
                      @"purple",@"pink",@"white",@"black",@"gray",@"secondary"];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"选择颜色"
                                                                message:nil
                                                         preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *k in keys) {
        UIAlertAction *a = [UIAlertAction actionWithTitle:CEColorMap()[k]
                                                    style:UIAlertActionStyleDefault
                                                  handler:^(UIAlertAction *a) {
            CEColorWrite(self->_prefKey, k);
            [self refreshDisplay];
        }];
        [ac addAction:a];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];

    UIViewController *vc = [self hostViewController];
    if (!vc) return;
    ac.popoverPresentationController.sourceView = self;
    ac.popoverPresentationController.sourceRect = self.bounds;
    [vc presentViewController:ac animated:YES completion:nil];
}

@end
