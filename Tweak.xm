//  CalEnhance 0.1.0
//  系统日历「年视图」增强：
//    1) 农历文字下方增加第二行，显示「法定节假日 / 二十四节气」
//    2) 顶部导航栏增加刷新按钮，拉取本机节假日日历 + 两个在线源
//
//  结构依据 CalProbe 0.2.0 实测：
//    CompactMonthWeekView             行视图，高 69.8，顶部 0.3 灰线
//    CompactMonthWeekDayOverlay       农历，20.7x12 @y=27.7，layer.contents 是预渲染图片，clipsToBounds=0
//    CompactMonthWeekTodayCircle      今天，41x41 @y=5.3，内部 _dayLabel + _overlayLabel
//    MainWindowRootViewController     顶部 UINavigationBar 右侧已有 3 个按钮
//
//  第二行基线：行内 y=41.9（Overlay 局部 y=14.2，今天圆局部 y=34.6），高度 10.7，字号 9
//  0.1.2：同日多名并列、清明去重、节气改橙色、自动联网、刷新按钮改挂自己的 navigationItem

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <EventKit/EventKit.h>
#import <objc/runtime.h>
#import <math.h>
#import <stdarg.h>
#include <roothide.h>

// 0.2.0：分布式通知中心（iOS 私有，本地声明）用于设置页→tweak 即时刷新
@interface NSDistributedNotificationCenter : NSNotificationCenter
+ (instancetype)defaultCenter;
- (void)postNotificationName:(NSString *)name object:(NSString *)object userInfo:(NSDictionary *)info;
@end

#define kTagSecondLine          0xCA1E01

// ---- 0.2.1：偏好读取（roothide 跨进程修正，与 CarPlayDate 同款）----
// 设置页运行在「设置」进程，CFPreferencesSetAppValue 写入后由 cfprefsd 落盘到
// jbroot 内的 plist。tweak 运行在 MobileCal 进程，只靠 CFPreferencesCopyAppValue
// 读不到那个域（这就是 0.2.0「改了没效果/关开关无效」的根因）。
// 修法：先从磁盘 plist 读回（jbroot 解析真实路径），再用 cfprefsd 域覆盖。
static NSString *const kCEPrefsDomain = @"com.123bnb.calenhance";
static NSString *const kCEPrefsPathLogical = @"/var/mobile/Library/Preferences/com.123bnb.calenhance.plist";
static NSString *const kCERefreshNotification = @"com.123bnb.calenhance.refresh";

static NSDictionary *CEPrefs(void) {
    CFStringRef d = (__bridge CFStringRef)kCEPrefsDomain;
    NSMutableDictionary *m = [NSMutableDictionary dictionary];
    // 1) 磁盘 plist：roothide 下 jbroot() 解析真实路径；rootless/rootful 恒等。
    NSString *resolved = jbroot(kCEPrefsPathLogical);
    NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:resolved];
    if (!file && ![resolved isEqualToString:kCEPrefsPathLogical])
        file = [NSDictionary dictionaryWithContentsOfFile:kCEPrefsPathLogical];
    if (file) [m addEntriesFromDictionary:file];
    // 2) cfprefsd 域覆盖（设置页写入优先）。强制同步，保证刚改的值立即可见。
    CFPreferencesAppSynchronize(d);
    CFArrayRef keys = CFPreferencesCopyKeyList(d, kCFPreferencesCurrentUser, kCFPreferencesAnyHost);
    if (keys) {
        for (CFIndex i = 0; i < CFArrayGetCount(keys); i++) {
            CFStringRef k = (CFStringRef)CFArrayGetValueAtIndex(keys, i);
            CFTypeRef v = CFPreferencesCopyAppValue(k, d);
            if (v) m[(__bridge NSString *)k] = (__bridge_transfer id)v;
        }
        CFRelease(keys);
    }
    return m;
}
static id CEPref(NSString *key) { return CEPrefs()[key]; }
static CGFloat CEFloat(NSString *k, CGFloat d) {
    id v = CEPref(k);
    if ([v respondsToSelector:@selector(floatValue)]) return [v floatValue];
    return d;
}
static NSInteger CEInt(NSString *k, NSInteger d) {
    id v = CEPref(k);
    if ([v respondsToSelector:@selector(integerValue)]) return [v integerValue];
    return d;
}
static BOOL CEBool(NSString *k, BOOL d) {
    id v = CEPref(k);
    if ([v respondsToSelector:@selector(boolValue)]) return [v boolValue];
    return d;
}
static NSString *CEStr(NSString *k, NSString *d) {
    id v = CEPref(k);
    if ([v isKindOfClass:[NSString class]]) return v;
    return d;
}

// 旧宏名保留为偏好读取，兼容正文既有引用
#define kSecondLineFontSize     CEFloat(@"fontSize", 9.0)
#define kSecondLineWidth        CEFloat(@"width", 64.0)
#define kSecondLineHeight       CEFloat(@"height", 10.7)
#define kSecondLineTopOverlay   CEFloat(@"topOverlay", 14.2)
#define kSecondLineTopCircle    CEFloat(@"topCircle", 34.6)
#define kSecondLineWidthCircle  CEFloat(@"widthCircle", 46.0)
#define kSecondLineFontCircle   CEFloat(@"fontCircle", 8.5)

static NSString *const kCalEnhanceVersion = @"0.2.5";

static void CEAppendName(NSMutableDictionary *map, NSString *key, NSString *name);
static void CEMergeMap(NSMutableDictionary *dst, NSDictionary *src);

#pragma mark - 最小日志（仅异常与刷新结果，不参与 UI）

static NSString *CELogPath(void) {
    return [[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/CalEnhance"]
            stringByAppendingPathComponent:@"calenhance.log"];
}

static void CELog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSString *line = [NSString stringWithFormat:@"%@ %@\n", [NSDate date], s];
    NSData *d = [line dataUsingEncoding:NSUTF8StringEncoding];

    // 1) App 容器  2) App tmp  3) 全局（沙箱拒绝则忽略）
    NSArray *dirs = @[
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/CalEnhance"],
        NSTemporaryDirectory(),
        @"/var/mobile/Library/Caches/CalEnhance",
    ];
    for (NSString *dir in dirs) {
        @try {
            [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:NULL];
            NSString *p = [dir stringByAppendingPathComponent:@"calenhance.log"];
            if (![[NSFileManager defaultManager] fileExistsAtPath:p]) {
                [[NSFileManager defaultManager] createFileAtPath:p contents:d attributes:nil];
            } else {
                NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
                [fh seekToEndOfFile];
                [fh writeData:d];
                [fh closeFile];
            }
        } @catch (id ex) {
            // 单个位置失败不影响其他位置
        }
    }
}

#pragma mark - 二十四节气（天文算法，1900-2100 通用，误差 < 1 分钟级）

static double CENorm360(double d) {
    double r = fmod(d, 360.0);
    return r < 0 ? r + 360.0 : r;
}

static double CEDeg2Rad(double d) {
    return d * M_PI / 180.0;
}

// 太阳视黄经（度），输入 UT 儒略日；Meeus 低精度公式，误差约 0.01°
static double CESunApparentLongitude(double jd) {
    double T  = (jd - 2451545.0) / 36525.0;
    double L0 = 280.46646 + 36000.76983 * T + 0.0003032 * T * T;
    double M  = 357.52911 + 35999.05029 * T - 0.0001537 * T * T;
    double C  = (1.914602 - 0.004817 * T - 0.000014 * T * T) * sin(CEDeg2Rad(M))
              + (0.019993 - 0.000101 * T) * sin(CEDeg2Rad(2.0 * M))
              + 0.000289 * sin(CEDeg2Rad(3.0 * M));
    double trueLong = L0 + C;
    double omega = 125.04 - 1934.136 * T;
    return CENorm360(trueLong - 0.00569 - 0.00478 * sin(CEDeg2Rad(omega)));
}

static double CEJDNow(void) {
    return [[NSDate date] timeIntervalSince1970] / 86400.0 + 2440587.5;
}

static double CEJDFromYMD(int y, int m, int d, double hour) {
    if (m <= 2) { y -= 1; m += 12; }
    int A = y / 100;
    int B = 2 - A + A / 4;
    return floor(365.25 * (y + 4716)) + floor(30.6001 * (m + 1)) + d + B - 1524.5 + hour / 24.0;
}

// 某年 24 节气，返回 { @"MM-dd" : @"立春" }
static NSDictionary<NSString *, NSString *> *CESolarTermsForYear(NSInteger year) {
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });

    NSString *cacheKey = [NSString stringWithFormat:@"%ld", (long)year];
    @synchronized (cache) {
        NSDictionary *hit = cache[cacheKey];
        if (hit) return hit;

        static NSString *names[24] = {
            @"春分", @"清明", @"谷雨", @"立夏", @"小满", @"芒种",
            @"夏至", @"小暑", @"大暑", @"立秋", @"处暑", @"白露",
            @"秋分", @"寒露", @"霜降", @"立冬", @"小雪", @"大雪",
            @"冬至", @"小寒", @"大寒", @"立春", @"雨水", @"惊蛰"
        };

        NSMutableDictionary *out = [NSMutableDictionary dictionary];

        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"MM-dd";
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        df.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:8 * 3600]; // 节气以北京时间为准

        // 北京时间当年 1 月 1 日 00:00 对应的 UT 儒略日
        double jd0 = CEJDFromYMD((int)year, 1, 1, 0.0) - 8.0 / 24.0;
        const int steps = 366 * 4;          // 每 6 小时一格
        const double stepHours = 6.0;

        for (int i = 0; i < 24; i++) {
            double target = i * 15.0;
            double prevDelta = -1.0;
            double prevJd = 0.0;
            BOOL found = NO;
            double hitJd = 0.0;

            for (int s = 0; s < steps; s++) {
                double jd = jd0 + (s * stepHours) / 24.0;
                double lambda = CESunApparentLongitude(jd);
                double delta = fmod(lambda - target + 360.0, 360.0);

                if (prevDelta >= 0 && prevDelta > 300.0 && delta < 60.0) {
                    // 区间内二分，找到黄经恰好等于 target 的时刻
                    double lo = prevJd, hi = jd;
                    for (int it = 0; it < 44; it++) {
                        double mid = (lo + hi) / 2.0;
                        double dm = fmod(CESunApparentLongitude(mid) - target + 360.0, 360.0);
                        if (dm > 180.0) lo = mid; else hi = mid;
                    }
                    hitJd = (lo + hi) / 2.0;
                    found = YES;
                    break;
                }
                prevDelta = delta;
                prevJd = jd;
            }

            if (!found) continue;

            NSDate *d = [NSDate dateWithTimeIntervalSince1970:(hitJd - 2440587.5) * 86400.0];
            NSString *key = [df stringFromDate:d];
            if (key) out[key] = names[i];
        }

        cache[cacheKey] = out;
        return out;
    }
}

#pragma mark - 节假日数据

@interface CalHolidayStore : NSObject

// 结构：{ "2026": { "05-05": ["劳动节"], "05-04": ["劳动节","青年节"] } }
// 同一天可能有多个名字，数组按优先级排序：在线源 > 本机日历 > 节气（节气不落盘）
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *> *yearMaps;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *> *diskCache;
@property (nonatomic, strong) NSMutableSet<NSNumber *> *loadingYears;
@property (nonatomic, strong) NSHashTable<UIView *> *overlays;
@property (nonatomic, strong) NSHashTable<UIView *> *circles;
@property (nonatomic, strong) dispatch_queue_t workQueue;
@property (nonatomic, assign) BOOL refreshing;
@property (nonatomic, weak) UINavigationBar *barRef;

+ (instancetype)shared;

- (NSAttributedString *)secondLineForDate:(NSDate *)date inverted:(BOOL)inverted fontSize:(CGFloat)fontSize;
- (void)decorateOverlayView:(UIView *)ov;
- (void)decorateTodayCircle:(UIView *)circle;

- (void)ensureRefreshButtonOnBar:(UINavigationBar *)bar;
- (void)ensureRefreshButtonInKeyWindow;
- (void)refreshTapped:(UIBarButtonItem *)sender;
- (void)refreshAll;

@end

@implementation CalHolidayStore

+ (instancetype)shared {
    static CalHolidayStore *inst = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        inst = [[CalHolidayStore alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _yearMaps = [NSMutableDictionary dictionary];
        _loadingYears = [NSMutableSet set];
        _overlays = [NSHashTable weakObjectsHashTable];
        _circles = [NSHashTable weakObjectsHashTable];
        _workQueue = dispatch_queue_create("com.123bnb.calenhance.work", DISPATCH_QUEUE_SERIAL);
        _diskCache = [NSMutableDictionary dictionary];
        [self loadDiskCache];
    }
    return self;
}

#pragma mark 路径与格式化

- (NSString *)cacheDirectory {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/CalEnhance"];
}

- (NSString *)cacheFilePath {
    return [[self cacheDirectory] stringByAppendingPathComponent:@"holidays.json"];
}

- (NSCalendar *)gregorianLocal {
    NSCalendar *cal = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    cal.timeZone = [NSTimeZone localTimeZone];
    return cal;
}

- (NSDateFormatter *)keyFormatter {
    static NSDateFormatter *df = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"MM-dd";
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        df.timeZone = [NSTimeZone localTimeZone];
    });
    return df;
}

- (NSString *)keyForDate:(NSDate *)date {
    if (!date) return nil;
    return [[self keyFormatter] stringFromDate:date];
}

- (NSInteger)yearForDate:(NSDate *)date {
    if (!date) return 0;
    NSDateComponents *c = [[self gregorianLocal] components:NSCalendarUnitYear fromDate:date];
    return c.year;
}

- (NSString *)yearKey:(NSInteger)year {
    return [NSString stringWithFormat:@"%ld", (long)year];
}

#pragma mark 磁盘缓存

- (void)loadDiskCache {
    @try {
        NSData *d = [NSData dataWithContentsOfFile:[self cacheFilePath]];
        if (!d.length) return;
        id obj = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            [(NSDictionary *)obj enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
                if (![k isKindOfClass:[NSString class]] || ![v isKindOfClass:[NSDictionary class]]) return;
                // 0.1.1 及以前的缓存是 { "05-05": "劳动节" }，这里统一升成数组
                NSMutableDictionary *year = [NSMutableDictionary dictionary];
                [(NSDictionary *)v enumerateKeysAndObjectsUsingBlock:^(id dk, id dv, BOOL *s2) {
                    if (![dk isKindOfClass:[NSString class]]) return;
                    if ([dv isKindOfClass:[NSString class]]) {
                        CEAppendName(year, dk, dv);
                    } else if ([dv isKindOfClass:[NSArray class]]) {
                        for (id n in (NSArray *)dv) {
                            if ([n isKindOfClass:[NSString class]]) CEAppendName(year, dk, n);
                        }
                    }
                }];
                self.diskCache[k] = year;
            }];
            CELog(@"[cache] 载入 %lu 年", (unsigned long)self.diskCache.count);
        }
    } @catch (id ex) {
        CELog(@"[cache] 读取失败 %@", ex);
    }
}

- (void)saveDiskCache {
    @try {
        [[NSFileManager defaultManager] createDirectoryAtPath:[self cacheDirectory]
                                 withIntermediateDirectories:YES
                                                  attributes:nil
                                                       error:NULL];
        NSData *d = [NSJSONSerialization dataWithJSONObject:self.diskCache
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:NULL];
        if (d) [d writeToFile:[self cacheFilePath] atomically:YES];
    } @catch (id ex) {
        CELog(@"[cache] 写入失败 %@", ex);
    }
}

#pragma mark 名称清洗

// 「正月初三」「腊月廿九」「十一月十一」这类是农历日期本身，不是节日名。
// 系统节假日日历会把春节假期逐日命名成这种，直接过滤，避免出现「春节/正月初三」。
static BOOL CELooksLikeLunarDay(NSString *s) {
    if (s.length < 3) return NO;
    NSString *head = nil;
    if ([s hasPrefix:@"正月"] || [s hasPrefix:@"冬月"] || [s hasPrefix:@"腊月"]) {
        head = [s substringToIndex:2];
    } else if ([s hasPrefix:@"十一月"] || [s hasPrefix:@"十二月"]) {
        head = [s substringToIndex:3];
    }
    if (!head) return NO;
    if (s.length <= head.length) return NO;          // 只有「正月」两个字，是月份名不是日期
    unichar c = [s characterAtIndex:head.length];
    return (c == 0x521D || c == 0x5EFF || c == 0x5341);   // 初 / 廿 / 十
}

// 去掉末尾的「节」，用于「清明节 / 清明」这种同名判断
static NSString *CEBaseName(NSString *s) {
    if ([s hasSuffix:@"节"] && s.length > 1) return [s substringToIndex:s.length - 1];
    return s;
}

static BOOL CEIsChineseNumeral(unichar c) {
    return c == 0x4E00 || c == 0x4E8C || c == 0x4E09 || c == 0x56DB || c == 0x4E94 ||
           c == 0x516D || c == 0x4E03 || c == 0x516B || c == 0x4E5D || c == 0x5341;
}

// 节气由插件自己算（solarTermForDate），不从外部数据取。
// 本机的「节假日」类日历（或第三方订阅日历）会把节气也做成全天事件，
// 混进节日数组后就会排到前面、并染成节日的红色。
static BOOL CEIsSolarTermName(NSString *s) {
    static NSSet *set = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        set = [NSSet setWithObjects:
               @"立春", @"雨水", @"惊蛰", @"春分", @"清明", @"谷雨",
               @"立夏", @"小满", @"芒种", @"夏至", @"小暑", @"大暑",
               @"立秋", @"处暑", @"白露", @"秋分", @"寒露", @"霜降",
               @"立冬", @"小雪", @"大雪", @"冬至", @"小寒", @"大寒", nil];
    });
    return [set containsObject:s];
}

// 裸农历日名：「初一」「初八」「十五」「廿三」「三十」。
// timor.tech 把春节假期逐日命名成这种，没有「正月」前缀，上面的函数认不出来。
// 「十一」保留（可能是国庆节的简称）。
static BOOL CELooksLikeBareLunarDay(NSString *s) {
    NSUInteger n = s.length;
    if (n < 2 || n > 3) return NO;
    unichar c0 = [s characterAtIndex:0];
    unichar c1 = [s characterAtIndex:1];

    if (c0 == 0x521D || c0 == 0x5EFF) {              // 初X / 廿X
        return n == 2 && CEIsChineseNumeral(c1);
    }
    if (c0 == 0x5341) {                              // 十X
        if (n != 2) return NO;
        if (c1 == 0x4E00) return NO;                 // 「十一」不动
        return CEIsChineseNumeral(c1);
    }
    if (n == 2 && (c0 == 0x4E8C || c0 == 0x4E09) && c1 == 0x5341) return YES;  // 二十 / 三十
    return NO;
}

static NSString *CENormalizeHolidayName(NSString *raw) {
    if (![raw isKindOfClass:[NSString class]] || raw.length == 0) return nil;

    NSString *s = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];

    // 多节合并的写法（如「国庆节、中秋节」）只取第一个
    NSArray *seps = @[@"、", @",", @"，"];
    for (NSString *sep in seps) {
        NSRange r = [s rangeOfString:sep];
        if (r.location != NSNotFound && r.location > 0) {
            s = [s substringToIndex:r.location];
        }
    }

    // 去掉括号补充说明
    for (NSString *br in @[@"（", @"("]) {
        NSRange r = [s rangeOfString:br];
        if (r.location != NSNotFound && r.location > 0) {
            s = [s substringToIndex:r.location];
        }
    }

    s = [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (s.length == 0 || s.length > 6) return nil;

    // 调休上班日不显示（角标已有「班」）
    if ([s containsString:@"班"] || [s containsString:@"补"] || [s isEqualToString:@"休"]) return nil;

    // 农历日期本身不是节日名
    if (CELooksLikeLunarDay(s)) return nil;
    if (CELooksLikeBareLunarDay(s)) return nil;
    // 节气不参与「节日」这条链路，交给 solarTermForDate 单独渲染（排在第二段、绿色）
    if (CEIsSolarTermName(s)) return nil;

    return s;
}

#pragma mark 合并工具

static void CEAppendName(NSMutableDictionary *map, NSString *key, NSString *name) {
    if (![key isKindOfClass:[NSString class]] || name.length == 0) return;
    // 所有来源（含旧缓存）统一过一遍清洗，避免「正月初三」这类残留在盘上
    NSString *clean = CENormalizeHolidayName(name);
    if (clean.length == 0) return;
    NSMutableArray *arr = map[key];
    if (!arr) {
        arr = [NSMutableArray array];
        map[key] = arr;
    }
    // 同名去重：清明节 / 清明 视为同一个，保留更长的正式名
    NSString *base = CEBaseName(clean);
    for (NSUInteger i = 0; i < arr.count; i++) {
        if (![CEBaseName(arr[i]) isEqualToString:base]) continue;
        if (clean.length > [arr[i] length]) arr[i] = clean;
        return;
    }
    [arr addObject:clean];
}

// 把 src（值可能是字符串或数组）并入 dst（值统一为有序数组），保序去重
static void CEMergeMap(NSMutableDictionary *dst, NSDictionary *src) {
    if (![src isKindOfClass:[NSDictionary class]]) return;
    [src enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
        if (![k isKindOfClass:[NSString class]]) return;
        if ([v isKindOfClass:[NSString class]]) {
            CEAppendName(dst, k, v);
        } else if ([v isKindOfClass:[NSArray class]]) {
            for (id n in (NSArray *)v) {
                if ([n isKindOfClass:[NSString class]]) CEAppendName(dst, k, n);
            }
        }
    }];
}

#pragma mark 本机节假日日历（EventKit）

- (NSMutableDictionary *)mapFromEventKitForYear:(NSInteger)year {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];

    @try {
        EKEventStore *store = [[EKEventStore alloc] init];
        NSArray<EKCalendar *> *cals = [store calendarsForEntityType:EKEntityTypeEvent];
        NSMutableArray<EKCalendar *> *holidayCals = [NSMutableArray array];

        for (EKCalendar *c in cals) {
            NSString *t = c.title ?: @"";
            NSString *lower = [t lowercaseString];
            if ([t containsString:@"节假日"] || [t containsString:@"中国大陆"] ||
                [lower containsString:@"holiday"] || [t containsString:@"Holiday"]) {
                [holidayCals addObject:c];
            }
        }
        if (holidayCals.count == 0) return out;

        NSCalendar *cal = [self gregorianLocal];
        NSDateComponents *sc = [[NSDateComponents alloc] init];
        sc.year = year; sc.month = 1; sc.day = 1;
        NSDate *start = [cal dateFromComponents:sc];
        sc.year = year + 1;
        NSDate *end = [cal dateFromComponents:sc];
        if (!start || !end) return out;

        NSPredicate *p = [store predicateForEventsWithStartDate:start endDate:end calendars:holidayCals];
        NSArray<EKEvent *> *events = [store eventsMatchingPredicate:p];
        NSDateFormatter *df = [self keyFormatter];

        for (EKEvent *e in events) {
            @try {
                if (!e.isAllDay) continue;
                NSString *name = CENormalizeHolidayName(e.title);
                if (!name) continue;

                NSDate *cursor = e.startDate;
                NSDate *last = e.endDate;               // 全天事件 end 为次日 00:00（不含）
                int guard = 0;

                while (cursor && [cursor compare:last] == NSOrderedAscending && guard++ < 40) {
                    NSDateComponents *dc = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay)
                                                  fromDate:cursor];
                    NSDate *day = [cal dateFromComponents:dc];
                    NSString *k = [df stringFromDate:day];
                    if (k) CEAppendName(out, k, name);
                    cursor = [cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:day options:0];
                }
            } @catch (id ex) {
                continue;
            }
        }
    } @catch (id ex) {
        CELog(@"[eventkit] %ld 年读取失败 %@", (long)year, ex);
    }

    return out;
}

#pragma mark 年份装载

- (NSMutableDictionary *)mapIfLoadedForYear:(NSInteger)year {
    return self.yearMaps[[self yearKey:year]];
}

// 合并优先级：在线源 > 磁盘缓存 > 本机日历（数组顺序即显示优先级）
// 磁盘缓存是上一次「在线 + 本机」的合并结果，比单次 EventKit 更完整。
- (void)applyYear:(NSInteger)year net:(NSDictionary *)net ek:(NSDictionary *)ek disk:(NSDictionary *)disk {
    NSMutableDictionary *merged = [NSMutableDictionary dictionary];
    CEMergeMap(merged, net);
    CEMergeMap(merged, disk);
    CEMergeMap(merged, ek);

    self.yearMaps[[self yearKey:year]] = merged;
    self.diskCache[[self yearKey:year]] = [merged mutableCopy];
    [self saveDiskCache];
    [self refreshAll];
}

- (void)asyncLoadYear:(NSInteger)year {
    if (year <= 0) return;
    NSNumber *yn = @(year);
    @synchronized (self.loadingYears) {
        if ([self.loadingYears containsObject:yn]) return;
        [self.loadingYears addObject:yn];
    }

    // 先用磁盘缓存顶上，避免白屏
    NSDictionary *disk = self.diskCache[[self yearKey:year]];
    if (disk.count > 0) {
        self.yearMaps[[self yearKey:year]] = [disk mutableCopy];
    }

    dispatch_async(self.workQueue, ^{
        NSDictionary *ek = [self mapFromEventKitForYear:year];

        dispatch_async(dispatch_get_main_queue(), ^{
            [self applyYear:year net:nil ek:ek disk:disk];
        });

        // 首次进入某年即联网，不再依赖手动点刷新
        [self fetchRemoteYear:year completion:^(NSDictionary *net) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (net.count > 0) {
                    [self applyYear:year net:net ek:ek disk:disk];
                }
                @synchronized (self.loadingYears) {
                    [self.loadingYears removeObject:yn];
                }
            });
        }];
    });
}

- (NSArray<NSString *> *)holidayNamesForDate:(NSDate *)date {
    if (!date) return nil;
    NSInteger year = [self yearForDate:date];
    if (year <= 0) return nil;

    NSDictionary *map = [self mapIfLoadedForYear:year];
    if (!map) {
        [self asyncLoadYear:year];
        return nil;
    }
    id v = map[[self keyForDate:date]];
    if ([v isKindOfClass:[NSArray class]]) return v;
    if ([v isKindOfClass:[NSString class]]) return @[v];
    return nil;
}

- (NSString *)solarTermForDate:(NSDate *)date {
    if (!date) return nil;
    NSDateComponents *c = [[self gregorianLocal] components:(NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay)
                                                 fromDate:date];
    NSDictionary *terms = CESolarTermsForYear(c.year);
    NSString *k = [NSString stringWithFormat:@"%02ld-%02ld", (long)c.month, (long)c.day];
    return terms[k];
}

#pragma mark 第二行文本

static BOOL CEColorIsLight(UIColor *c) {
    if (!c) return YES;
    CGFloat r = 0, g = 0, b = 0, a = 1;
    if ([c getRed:&r green:&g blue:&b alpha:&a]) {
        return (0.299 * r + 0.587 * g + 0.114 * b) > 0.6;
    }
    CGFloat w = 0;
    if ([c getWhite:&w alpha:&a]) return w > 0.6;
    return YES;
}

// 0.2.0：预设色板名称 -> UIColor，未识别回退到 fallback
static UIColor *CEColorFromName(NSString *name, UIColor *fallback) {
    if (!name) return fallback;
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
    return fallback;
}

- (NSAttributedString *)secondLineForDate:(NSDate *)date inverted:(BOOL)inverted fontSize:(CGFloat)fontSize {
    if (!date) return nil;

    NSArray<NSString *> *names = nil;
    NSString *term = nil;

    @try {
        names = [self holidayNamesForDate:date];
        term = [self solarTermForDate:date];
    } @catch (id ex) {
        CELog(@"[text] %@", ex);
        return nil;
    }

    if (names.count == 0 && term.length == 0) return nil;

    // 同名去重：清明节 / 清明 只保留节日全名（0.2.0 可关）
    BOOL doDedup = CEBool(@"dedup", YES);
    NSMutableArray<NSString *> *holidays = [NSMutableArray array];
    for (NSString *n in names) {
        if (doDedup && term.length && [CEBaseName(n) isEqualToString:CEBaseName(term)]) {
            term = nil;
        }
        if (n.length && ![holidays containsObject:n]) [holidays addObject:n];
    }

    // 最多 N 段（0.2.0 可调）：节日优先，其次节气
    // 0.2.3：二选一开关 showTwo —— 关=只显示1条，开=最多2条（砍掉放不下的第3条）
    NSInteger maxParts = CEBool(@"showTwo", YES) ? 2 : 1;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    NSMutableArray<NSNumber *> *partIsTerm = [NSMutableArray array];
    for (NSString *n in holidays) {
        if ((NSInteger)parts.count >= maxParts) break;
        [parts addObject:n];
        [partIsTerm addObject:@NO];
    }
    if (term.length && (NSInteger)parts.count < maxParts) {
        [parts addObject:term];
        [partIsTerm addObject:@YES];
    }
    if (parts.count == 0) return nil;

    CGFloat weight = CEBool(@"bold", YES) ? UIFontWeightSemibold : UIFontWeightRegular;
    UIFont *font = [UIFont systemFontOfSize:fontSize weight:weight];
    // 0.2.5：今天格文字颜色也走独立色板（today*），默认白保证红底可读，但可自由调；
    //        普通格仍走 holidayColor/termColor/sepColor。
    UIColor *red = inverted ? CEColorFromName(CEStr(@"todayHolidayColor", @"white"), [UIColor whiteColor])
                            : CEColorFromName(CEStr(@"holidayColor", @"red"), [UIColor systemRedColor]);
    UIColor *termColor = inverted ? CEColorFromName(CEStr(@"todayTermColor", @"white"), [UIColor whiteColor])
                                  : CEColorFromName(CEStr(@"termColor", @"green"), [UIColor systemGreenColor]);

    // 分隔符只表示「这里断开」；今天格默认半透明白，同样可调。
    UIColor *sepBase = inverted ? CEColorFromName(CEStr(@"todaySepColor", @"white"), [UIColor whiteColor])
                                : CEColorFromName(CEStr(@"sepColor", @"secondary"), [UIColor secondaryLabelColor]);
    UIColor *sepColor = inverted ? [sepBase colorWithAlphaComponent:0.72] : sepBase;
    NSDictionary *sepAttrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: sepColor};

    NSMutableAttributedString *as = [[NSMutableAttributedString alloc] init];
    for (NSUInteger i = 0; i < parts.count; i++) {
        BOOL isTerm = [partIsTerm[i] boolValue];
        UIColor *c = isTerm ? termColor : red;
        NSDictionary *attrs = @{NSFontAttributeName: font, NSForegroundColorAttributeName: c};

        if (i > 0) {
            [as appendAttributedString:[[NSAttributedString alloc] initWithString:@"/" attributes:sepAttrs]];
        }
        [as appendAttributedString:[[NSAttributedString alloc] initWithString:parts[i] attributes:attrs]];
    }

    return as;
}

#pragma mark 视图装饰

- (void)ensureSecondLineLabelInView:(UIView *)host {
    UILabel *lab = (UILabel *)[host viewWithTag:kTagSecondLine];
    if (lab) return;

    lab = [[UILabel alloc] initWithFrame:CGRectZero];
    lab.tag = kTagSecondLine;
    lab.backgroundColor = [UIColor clearColor];
    lab.textAlignment = NSTextAlignmentCenter;
    lab.numberOfLines = 1;
    lab.adjustsFontSizeToFitWidth = YES;
    lab.minimumScaleFactor = 0.85;
    lab.userInteractionEnabled = NO;
    lab.opaque = NO;
    [host addSubview:lab];
}

- (void)applySecondLineToHost:(UIView *)host
                         date:(NSDate *)date
                          top:(CGFloat)top
                     inverted:(BOOL)inverted
                        width:(CGFloat)w
                     fontSize:(CGFloat)fontSize {
    if (!host) return;

    UILabel *lab = (UILabel *)[host viewWithTag:kTagSecondLine];

    if (!date) {
        if (lab) lab.hidden = YES;
        return;
    }
    if (host.bounds.size.width < 1.0) return;       // 尚未完成布局，等 layoutSubviews 再来

    NSAttributedString *as = [self secondLineForDate:date inverted:inverted fontSize:fontSize];

    if (!as) {
        if (lab) lab.hidden = YES;
        return;
    }

    [self ensureSecondLineLabelInView:host];
    lab = (UILabel *)[host viewWithTag:kTagSecondLine];
    if (!lab) return;

    lab.hidden = NO;
    lab.attributedText = as;

    CGFloat h = kSecondLineHeight;
    lab.frame = CGRectMake((host.bounds.size.width - w) / 2.0, top, w, h);
}

- (void)decorateOverlayView:(UIView *)ov {
    if (!ov) return;
    if (!CEBool(@"enabled", YES)) { UILabel *l = [ov viewWithTag:kTagSecondLine]; l.hidden = YES; return; }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self decorateOverlayView:ov];
        });
        return;
    }

    @try {
        [self.overlays addObject:ov];
        if (ov.hidden || ov.alpha < 0.01) return;

        NSDate *date = nil;
        @try { date = [ov valueForKey:@"date"]; } @catch (id ex) {}

        [self applySecondLineToHost:ov date:date top:kSecondLineTopOverlay inverted:NO
                              width:kSecondLineWidth fontSize:kSecondLineFontSize];
    } @catch (id ex) {
        CELog(@"[decorate-overlay] %@", ex);
    }
}

- (void)decorateTodayCircle:(UIView *)circle {
    if (!circle) return;
    if (!CEBool(@"enabled", YES)) { UILabel *l = [circle viewWithTag:kTagSecondLine]; l.hidden = YES; return; }
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self decorateTodayCircle:circle];
        });
        return;
    }

    @try {
        [self.circles addObject:circle];
        // 0.2.5：胶囊背景在 drawRect 里画到 bounds 之外（向下延伸），
        // 必须 clipsToBounds=NO 才能让超出部分显示；系统数字/农历照常画在其上。
        circle.clipsToBounds = NO;

        NSDate *date = nil;
        @try {
            id cd = [circle valueForKey:@"calendarDate"];
            SEL dsel = NSSelectorFromString(@"date");
            if ([cd respondsToSelector:dsel]) {
                IMP imp = [cd methodForSelector:dsel];
                date = ((NSDate *(*)(__unsafe_unretained id, SEL))imp)(cd, dsel);
            }
        } @catch (id ex) {}

        // 今天格子是实心圆：按农历文字颜色（实测为白色）判断底色深浅，
        // 深底用白字并整体上移 1.4pt，保证 8pt 字全部落在圆内。
        UIColor *overlayColor = nil;
        UILabel *overlayLabel = nil;
        @try { overlayLabel = (UILabel *)[circle valueForKey:@"overlayLabel"]; } @catch (id ex) {}
        @try { overlayColor = [overlayLabel textColor]; } @catch (id ex) {}
        // 0.2.5：胶囊模式下可隐藏系统农历（_overlayLabel），只留数字+节假日两行；
        //        关闭胶囊时始终恢复系统农历。
        @try {
            if (overlayLabel) {
                BOOL showLunar = CEBool(@"capsuleShowToday", YES) || !CEBool(@"todayCapsule", YES);
                overlayLabel.hidden = !showLunar;
            }
        } @catch (id ex) {}
        BOOL inverted = (overlayColor != nil) ? CEColorIsLight(overlayColor) : NO;
        // 0.2.5：胶囊开启时今天格第二行下移到胶囊中下部；关闭时沿用原圆内位置。
        CGFloat top;
        if (CEBool(@"todayCapsule", YES)) {
            CGFloat H = CEFloat(@"todayCapsuleHeight", 60.0);
            top = H - 19.0;                 // 落在竖向胶囊下半部、灰点上方
            if (top < kSecondLineTopCircle - 1.4) top = kSecondLineTopCircle - 1.4;
        } else {
            top = inverted ? (kSecondLineTopCircle - 1.4) : kSecondLineTopCircle;
        }

        [self applySecondLineToHost:circle date:date top:top inverted:inverted
                              width:kSecondLineWidthCircle fontSize:kSecondLineFontCircle];
    } @catch (id ex) {
        CELog(@"[decorate-circle] %@", ex);
    }
}

- (void)refreshAll {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self refreshAll];
        });
        return;
    }

    for (UIView *v in self.overlays.allObjects) {
        [self decorateOverlayView:v];
    }
    for (UIView *v in self.circles.allObjects) {
        [self decorateTodayCircle:v];
    }
}

#pragma mark 顶部刷新按钮

- (UIWindow *)keyWindow {
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            if (sc.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                if (w.isKeyWindow) return w;
            }
        }
    }
    return [UIApplication sharedApplication].keyWindow;
}

static UINavigationBar *CEFindNavigationBar(UIView *v) {
    if ([v isKindOfClass:[UINavigationBar class]]) {
        UINavigationBar *b = (UINavigationBar *)v;
        if (b.window && b.topItem && !b.hidden && b.alpha > 0.01 && b.bounds.size.height > 1.0) return b;
    }
    for (UIView *s in v.subviews) {
        UINavigationBar *r = CEFindNavigationBar(s);
        if (r) return r;
    }
    return nil;
}

static BOOL CEViewTreeHasVisibleClass(UIView *v, Class target, NSInteger depth) {
    if (!v || depth > 48) return NO;
    if (v.hidden || v.alpha < 0.01) return NO;
    if ([v isKindOfClass:target]) return YES;
    for (UIView *s in v.subviews) {
        if (CEViewTreeHasVisibleClass(s, target, depth + 1)) return YES;
    }
    return NO;
}

// 月视图才需要刷新按钮（年视图不显示节气）。用视图树判断，
// 不依赖控制器层级——日历的导航结构是私有的，靠不住。
static BOOL CEWindowHasVisibleMonthView(UIWindow *win) {
    Class c = objc_getClass("CompactMonthWeekView");
    if (!c || !win) return NO;
    return CEViewTreeHasVisibleClass(win, c, 0);
}

- (BOOL)itemHasRefreshButton:(UINavigationItem *)item {
    for (NSArray *arr in @[item.rightBarButtonItems ?: @[], item.leftBarButtonItems ?: @[]]) {
        for (UIBarButtonItem *b in arr) {
            if (b.target == self && b.action == @selector(refreshTapped:)) return YES;
        }
    }
    return NO;
}

// 由 UINavigationBar 的 layoutSubviews 驱动：不管 push / pop / 系统重设 items，
// 只要导航栏重新布局，就在当前显示的那个 item 上校验并补装。
- (void)ensureRefreshButtonOnBar:(UINavigationBar *)bar {
    if (!CEBool(@"enabled", YES)) return;
    if (!CEBool(@"refreshButton", YES)) return;
    if (![bar isKindOfClass:[UINavigationBar class]]) return;
    if (bar.hidden || bar.alpha < 0.01 || bar.bounds.size.height < 1.0) return;

    UINavigationItem *item = bar.topItem;
    if (!item) return;
    if ([self itemHasRefreshButton:item]) return;

    // 只有确认是月视图后才缓存；否则每次重新判断（首次布局时月视图可能还没建出来）
    static __weak UINavigationItem *cachedItem = nil;
    static BOOL cachedIsMonth = NO;
    if (item != cachedItem || !cachedIsMonth) {
        cachedItem = item;
        cachedIsMonth = CEWindowHasVisibleMonthView(bar.window);
    }
    if (!cachedIsMonth) return;

    UIImage *icon = [UIImage systemImageNamed:@"arrow.clockwise"];
    UIBarButtonItem *btn = [[UIBarButtonItem alloc] initWithImage:icon
                                                            style:UIBarButtonItemStylePlain
                                                           target:self
                                                           action:@selector(refreshTapped:)];
    btn.accessibilityLabel = @"刷新节假日";

    NSMutableArray *arr = [(item.rightBarButtonItems ?: @[]) mutableCopy];
    [arr addObject:btn];        // 追加到数组尾部 = 显示在最左侧，避开搜索与加号
    item.rightBarButtonItems = arr;
}

// 首次启动时导航栏的布局早于月视图创建，那时判断不出「这是月视图」。
// 由月视图自己的布局回调驱动一次，补上首次安装。
- (void)ensureRefreshButtonInKeyWindow {
    UINavigationBar *bar = self.barRef;
    if (!bar || !bar.window) {
        UIWindow *win = [self keyWindow];
        bar = win ? CEFindNavigationBar(win) : nil;
        self.barRef = bar;
    }
    if (bar) [self ensureRefreshButtonOnBar:bar];
}

#pragma mark 提示条

- (void)showToast:(NSString *)text {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self showToast:text]; });
        return;
    }
    UIWindow *win = [self keyWindow];
    if (!win) return;

    UILabel *lab = [[UILabel alloc] initWithFrame:CGRectZero];
    lab.text = text;
    lab.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    lab.textColor = [UIColor whiteColor];
    lab.textAlignment = NSTextAlignmentCenter;
    lab.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.72];
    lab.layer.cornerRadius = 14;
    lab.layer.masksToBounds = YES;
    lab.alpha = 0;

    CGSize sz = [text sizeWithAttributes:@{NSFontAttributeName: lab.font}];
    CGFloat w = sz.width + 28;
    lab.frame = CGRectMake((win.bounds.size.width - w) / 2.0, win.bounds.size.height - 130, w, 28);
    [win addSubview:lab];

    [UIView animateWithDuration:0.2 animations:^{ lab.alpha = 1.0; } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.35 delay:1.5 options:0 animations:^{ lab.alpha = 0; } completion:^(BOOL done) {
            [lab removeFromSuperview];
        }];
    }];
}

#pragma mark 在线源

- (NSMutableDictionary *)parseHolidayJSON:(NSData *)data {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];

    id root = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    if (![root isKindOfClass:[NSDictionary class]]) return out;

    // 源 1：timor.tech  {"holiday":{"01-01":{"holiday":true,"name":"元旦","date":"2026-01-01"}}}
    id hol = [(NSDictionary *)root objectForKey:@"holiday"];
    if ([hol isKindOfClass:[NSDictionary class]]) {
        [(NSDictionary *)hol enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) {
            if (![v isKindOfClass:[NSDictionary class]]) return;
            NSDictionary *e = (NSDictionary *)v;
            if (![e[@"holiday"] boolValue]) return;
            NSString *name = CENormalizeHolidayName(e[@"name"]);
            NSString *date = e[@"date"];
            if (!name || ![date isKindOfClass:[NSString class]] || date.length < 10) return;
            CEAppendName(out, [date substringFromIndex:5], name);   // "2026-01-01" -> "01-01"
        }];
    }

    // 源 2：holiday-cn  {"days":[{"name":"元旦","date":"2026-01-01","isOffDay":true}]}
    id days = [(NSDictionary *)root objectForKey:@"days"];
    if ([days isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)days) {
            if (![v isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *e = (NSDictionary *)v;
            if (![e[@"isOffDay"] boolValue]) continue;
            NSString *name = CENormalizeHolidayName(e[@"name"]);
            NSString *date = e[@"date"];
            if (!name || ![date isKindOfClass:[NSString class]] || date.length < 10) continue;
            CEAppendName(out, [date substringFromIndex:5], name);
        }
    }

    return out;
}

- (void)fetchRemoteYear:(NSInteger)year completion:(void (^)(NSDictionary<NSString *, NSString *> *map))completion {
    NSString *y = [NSString stringWithFormat:@"%ld", (long)year];
    NSArray<NSString *> *urls = @[
        [NSString stringWithFormat:@"https://timor.tech/api/holiday/year/%@", y],
        [NSString stringWithFormat:@"https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/%@.json", y],
        [NSString stringWithFormat:@"https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/%@.json", y],
    ];
    [self tryURLs:urls index:0 completion:completion];
}

- (void)tryURLs:(NSArray<NSString *> *)urls
           index:(NSInteger)index
      completion:(void (^)(NSDictionary<NSString *, NSString *> *map))completion {
    if (index >= urls.count) {
        completion(nil);
        return;
    }

    NSURL *url = [NSURL URLWithString:urls[index]];
    if (!url) {
        [self tryURLs:urls index:index + 1 completion:completion];
        return;
    }

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 10.0;
    req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [req setValue:[NSString stringWithFormat:@"CalEnhance/%@", kCalEnhanceVersion]
        forHTTPHeaderField:@"User-Agent"];

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
                                                                completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSDictionary *map = nil;
        if (data.length > 0) {
            @try { map = [self parseHolidayJSON:data]; } @catch (id ex) { map = nil; }
        }
        if (map.count > 0) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(map); });
        } else {
            [self tryURLs:urls index:index + 1 completion:completion];
        }
    }];
    [task resume];
}

- (void)refreshTapped:(UIBarButtonItem *)sender {
    if (self.refreshing) return;
    self.refreshing = YES;
    [self showToast:@"正在刷新节假日…"];

    NSInteger currentYear = [self yearForDate:[NSDate date]];
    NSArray<NSNumber *> *years = @[@(currentYear), @(currentYear + 1)];   // 12 月即可拉明年

    [self fetchRemoteYear:years[0].integerValue completion:^(NSDictionary *m0) {
        [self fetchRemoteYear:years[1].integerValue completion:^(NSDictionary *m1) {
            NSInteger okCount = (m0.count > 0 ? 1 : 0) + (m1.count > 0 ? 1 : 0);

            dispatch_async(self.workQueue, ^{
                NSMutableDictionary *results = [NSMutableDictionary dictionary];
                for (NSInteger i = 0; i < years.count; i++) {
                    NSInteger yy = years[i].integerValue;
                    NSMutableDictionary *m = [NSMutableDictionary dictionary];
                    NSDictionary *disk = self.diskCache[[self yearKey:yy]];
                    NSDictionary *ek = [self mapFromEventKitForYear:yy];
                    NSDictionary *net = (i == 0 ? m0 : m1);
                    CEMergeMap(m, net);     // 在线最优先
                    CEMergeMap(m, disk);
                    CEMergeMap(m, ek);
                    results[[self yearKey:yy]] = m;
                }

                dispatch_async(dispatch_get_main_queue(), ^{
                    [results enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSMutableDictionary *v, BOOL *stop) {
                        self.yearMaps[k] = v;
                        self.diskCache[k] = [v mutableCopy];
                    }];
                    [self saveDiskCache];
                    [self refreshAll];

                    self.refreshing = NO;
                    if (okCount == 0) {
                        [self showToast:@"网络不可用，已用本机日历数据"];
                    } else {
                        [self showToast:@"节假日已更新"];
                    }
                    CELog(@"[refresh] 在线源成功 %ld/2, 年份 %@", (long)okCount, years);
                });
            });
        }];
    }];
}

@end


#pragma mark - 手动 hook（不依赖 CydiaSubstrate）

// 实测教训一：Logos 的 %hook 会让 dylib 依赖
// /Library/Frameworks/CydiaSubstrate.framework/CydiaSubstrate。
// roothide 上只有 libellekit，dyld 找不到该库就整包加载失败——
// 不崩溃、无效果、连构造函数里的日志都写不出来。
//
// 实测教训二：class_getInstanceMethod 会沿继承链命中父类方法，
// 直接 method_setImplementation 会把 UIView / UIViewController 的
// 实现改掉，污染整个 App。必须 class_addMethod 优先。

static int gHookOK   = 0;
static int gHookFail = 0;
static NSMutableArray *gHookNotes = nil;

static void CENote(NSString *s) {
    if (!gHookNotes) gHookNotes = [NSMutableArray array];
    [gHookNotes addObject:s];
}

// 只在目标类自己有实现时替换；继承来的则在子类上新装一个，
// 这样原实现（父类）不受影响，block 里调用它也是安全的。
static BOOL CEApply(Class cls, SEL sel, IMP newImp) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    if (!class_addMethod(cls, sel, newImp, method_getTypeEncoding(m))) {
        method_setImplementation(m, newImp);
    }
    return YES;
}

// 0.2.0：hook 类方法（灰点定位 +... 是类方法，CEApply 只处理实例方法）
static BOOL CEApplyClass(Class cls, SEL sel, IMP newImp) {
    Method m = class_getClassMethod(cls, sel);
    if (!m) return NO;
    Class meta = object_getClass(cls);
    if (!class_addMethod(meta, sel, newImp, method_getTypeEncoding(m))) {
        method_setImplementation(m, newImp);
    }
    return YES;
}

static void CEInstallHooks(void) {
    Class cOverlay = objc_getClass("CompactMonthWeekDayOverlay");
    Class cCircle  = objc_getClass("CompactMonthWeekTodayCircle");
    Class cWeek    = objc_getClass("CompactMonthWeekView");
    Class cRoot    = objc_getClass("MainWindowRootViewController");

    CENote([NSString stringWithFormat:@"classes overlay=%d circle=%d week=%d root=%d",
            cOverlay != nil, cCircle != nil, cWeek != nil, cRoot != nil]);

    // ---------- 农历覆盖层（普通日期） ----------
    if (cOverlay) {
        SEL sel = sel_registerName("update");
        Method m = class_getInstanceMethod(cOverlay, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            IMP ni = imp_implementationWithBlock(^(id _self) {
                ((void (*)(id, SEL))orig)(_self, sel);
                [[CalHolidayStore shared] decorateOverlayView:_self];
            });
            if (CEApply(cOverlay, sel, ni)) gHookOK++; else gHookFail++;
        } else { gHookFail++; CENote(@"-update 不存在"); }

        sel = sel_registerName("setDate:");
        m = class_getInstanceMethod(cOverlay, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            IMP ni = imp_implementationWithBlock(^(id _self, NSDate *d) {
                ((void (*)(id, SEL, id))orig)(_self, sel, d);
                [[CalHolidayStore shared] decorateOverlayView:_self];
            });
            if (CEApply(cOverlay, sel, ni)) gHookOK++; else gHookFail++;
        } else { gHookFail++; CENote(@"-setDate: 不存在"); }
    } else {
        gHookFail += 2;
    }

    // ---------- 今天的格子 ----------
    if (cCircle) {
        // 0.2.5 竖向胶囊：接管 drawRect，把红圆画成上下半圆的竖向胶囊。
        // 关键：不改 frame/bounds（系统布局完全不动），只把胶囊向下画到 bounds 之外；
        //       decorateTodayCircle 已设 clipsToBounds=NO，超出部分可见。
        //       useTodayColors=NO 的格子（非今天）一律走原实现，绝不影响别的日期。
        SEL drSel = sel_registerName("drawRect:");
        Method drm = class_getInstanceMethod(cCircle, drSel);
        if (drm) {
            IMP drOrig = method_getImplementation(drm);
            IMP drNew = imp_implementationWithBlock(^(id _self, CGRect rect) {
                BOOL on = CEBool(@"enabled", YES) && CEBool(@"todayCapsule", YES);
                BOOL today = NO;
                @try { today = [[_self valueForKey:@"useTodayColors"] boolValue]; } @catch (id ex) {}
                if (!on || !today) {
                    ((void (*)(id, SEL, CGRect))drOrig)(_self, drSel, rect);
                    return;
                }
                UIView *v = (UIView *)_self;
                CGFloat w = rect.size.width;
                CGFloat H = CEFloat(@"todayCapsuleHeight", 60.0);
                if (w < 1.0) { ((void (*)(id, SEL, CGRect))drOrig)(_self, drSel, rect); return; }
                if (H < w) H = w;
                CGFloat radius = w / 2.0;
                CGRect cap = CGRectMake(rect.origin.x, rect.origin.y, w, H);

                UIColor *fill = nil;
                @try { fill = [v backgroundColor]; } @catch (id ex) {}
                // backgroundColor 在非绘制期可能已清空，兜底系统红
                UIColor *sysRed = [UIColor colorWithRed:1.0 green:0.231 blue:0.188 alpha:1.0];
                if (!fill) fill = sysRed;
                CGColorRef cg = fill.CGColor;
                if (CGColorGetNumberOfComponents(cg) < 4) fill = sysRed;

                CGContextRef ctx = UIGraphicsGetCurrentContext();
                if (!ctx) { ((void (*)(id, SEL, CGRect))drOrig)(_self, drSel, rect); return; }
                CGContextSaveGState(ctx);
                UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:cap cornerRadius:radius];
                CGContextSetFillColorWithColor(ctx, fill.CGColor);
                CGContextAddPath(ctx, p.CGPath);
                CGContextFillPath(ctx);
                CGContextRestoreGState(ctx);
            });
            if (CEApply(cCircle, drSel, drNew)) gHookOK++; else gHookFail++;
            CENote([NSString stringWithFormat:@"胶囊 drawRect hook 已装 (H=%.1f)", CEFloat(@"todayCapsuleHeight", 60.0)]);
        } else { gHookFail++; CENote(@"todayCircle -drawRect: 不存在，胶囊未装"); }

        SEL sel = sel_registerName("updateOverlay");
        Method m = class_getInstanceMethod(cCircle, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            IMP ni = imp_implementationWithBlock(^(id _self) {
                ((void (*)(id, SEL))orig)(_self, sel);
                [[CalHolidayStore shared] decorateTodayCircle:_self];
            });
            if (CEApply(cCircle, sel, ni)) gHookOK++; else gHookFail++;
        } else { gHookFail++; CENote(@"-updateOverlay 不存在"); }

        sel = sel_registerName("layoutSubviews");
        m = class_getInstanceMethod(cCircle, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            IMP ni = imp_implementationWithBlock(^(id _self) {
                ((void (*)(id, SEL))orig)(_self, sel);
                [[CalHolidayStore shared] decorateTodayCircle:_self];
            });
            if (CEApply(cCircle, sel, ni)) gHookOK++; else gHookFail++;
        } else { gHookFail++; CENote(@"circle -layoutSubviews 不存在"); }
    } else {
        gHookFail += 2;
    }

    // ---------- 0.2.0 灰点下移：hook 类方法 +eventMarkerPositionForColumnWidth:... ----------
    // 探针实测该方法返回灰点定位 CGPoint，是灰点 Y 的公共计算入口；
    // 只 hook 这一个主入口，避免和 +_eventMarkerYPositionCompressed: 双重叠加。
    if (cWeek) {
        SEL dpSel = sel_registerName("eventMarkerPositionForColumnWidth:rowHeight:compressed:showingOverlay:");
        Method dm = class_getClassMethod(cWeek, dpSel);
        if (dm) {
            IMP dOrig = method_getImplementation(dm);
            IMP dNew = imp_implementationWithBlock(^(id _self, CGFloat cw, CGFloat rh, BOOL compressed, BOOL overlay) {
                CGPoint p = ((CGPoint (*)(id, SEL, CGFloat, CGFloat, BOOL, BOOL))dOrig)
                            (_self, dpSel, cw, rh, compressed, overlay);
                CGFloat dy = CEFloat(@"dotOffsetY", 3.0);
                if (fabs(dy) > 0.01) p.y += dy;
                return p;
            });
            if (CEApplyClass(cWeek, dpSel, dNew)) gHookOK++; else gHookFail++;
            CENote([NSString stringWithFormat:@"灰点下移 hook 已装 (dotOffsetY=%.1f)", CEFloat(@"dotOffsetY", 3.0)]);
        } else {
            gHookFail++;
            CENote(@"+eventMarkerPositionForColumnWidth:... 不存在，灰点下移未装");
        }
    }

    // ---------- 周视图：布局后重定位 ----------
    if (cWeek) {
        SEL sel = sel_registerName("layoutSubviews");
        Method m = class_getInstanceMethod(cWeek, sel);
        if (m) {
            IMP orig = method_getImplementation(m);
            IMP ni = imp_implementationWithBlock(^(id _self) {
                ((void (*)(id, SEL))orig)(_self, sel);
                for (UIView *v in [(UIView *)_self subviews]) {
                    if ([NSStringFromClass([v class]) isEqualToString:@"CompactMonthWeekDayOverlay"]) {
                        [[CalHolidayStore shared] decorateOverlayView:v];
                    }
                }
                // 月视图已就绪，补上首次安装；0.5 秒节流，避免滚动时反复找导航栏
                static CFAbsoluteTime lastEnsure = 0;
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (now - lastEnsure > 0.5) {
                    lastEnsure = now;
                    [[CalHolidayStore shared] ensureRefreshButtonInKeyWindow];
                }
            });
            if (CEApply(cWeek, sel, ni)) gHookOK++; else gHookFail++;
        } else { gHookFail++; CENote(@"week -layoutSubviews 不存在"); }
    } else {
        gHookFail++;
    }

    // ---------- 导航栏：刷新按钮随 item 变化自愈 ----------
    // 日历的容器控制器在 push/pop 时不走 viewWillAppear，按钮会随系统重设 items 丢失。
    // 挂在导航栏布局上：任何一次重新布局都校验一遍当前 topItem。
    {
        Class cBar = objc_getClass("UINavigationBar");
        if (cBar) {
            SEL sel = sel_registerName("layoutSubviews");
            Method m = class_getInstanceMethod(cBar, sel);
            if (m) {
                IMP orig = method_getImplementation(m);
                IMP ni = imp_implementationWithBlock(^(id _self) {
                    ((void (*)(id, SEL))orig)(_self, sel);
                    [[CalHolidayStore shared] ensureRefreshButtonOnBar:_self];
                });
                if (CEApply(cBar, sel, ni)) gHookOK++; else gHookFail++;
            } else { gHookFail++; CENote(@"UINavigationBar -layoutSubviews 不存在"); }
        } else {
            gHookFail++;
            CENote(@"UINavigationBar 不存在");
        }
    }
}

#pragma mark - 入口

__attribute__((constructor))
static void CalEnhanceInit(void) {
    @autoreleasepool {
        CEInstallHooks();

        // 0.2.0：设置页改完偏好发分布式通知，tweak 收到后即时刷新（无需重启 App）
        [[NSDistributedNotificationCenter defaultCenter]
            addObserverForName:kCERefreshNotification object:nil queue:[NSOperationQueue mainQueue]
            usingBlock:^(NSNotification *note) {
                [[CalHolidayStore shared] refreshAll];
            }];

        CELog(@"CalEnhance %@ loaded pid=%d", kCalEnhanceVersion, getpid());
        CELog(@"hook ok=%d fail=%d", gHookOK, gHookFail);
        for (NSString *n in gHookNotes) {
            CELog(@"  %@", n);
        }

        // hook 全失败时弹一次，避免再出现「装了完全没反应、也没日志」
        if (gHookOK == 0) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                UIWindow *w = nil;
                for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
                    if (![sc isKindOfClass:[UIWindowScene class]]) continue;
                    for (UIWindow *x in ((UIWindowScene *)sc).windows) {
                        if (x.isKeyWindow) { w = x; break; }
                    }
                }
                UIAlertController *ac =
                    [UIAlertController alertControllerWithTitle:@"CalEnhance 未挂上"
                                                         message:[NSString stringWithFormat:
                                     @"日历类未找到，hook 0/%d。\n日志：%@",
                                     gHookFail, CELogPath()]
                                                  preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"好"
                                                       style:UIAlertActionStyleDefault
                                                     handler:nil]];
                [w.rootViewController presentViewController:ac animated:YES completion:nil];
            });
        }
    }
}
