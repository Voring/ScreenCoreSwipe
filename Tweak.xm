//
//  Tweak.xm
//  ScreenCoreSwipe  v0.1.2
//
//  实现方式照抄 gracesplit（Voring/gracesplit）的底部上滑触发：
//    借系统 Home 上滑手势（SBFluidSwitcherGestureManager 的 bottom edge pan），
//    在 system 收尾时改掉去向（不激活 App、不进多任务），松手后执行自己的动作。
//  唯一区别：动作不是"开自己的浮窗"，而是调 ScreenCore 的「全屏转分屏」入口：
//     void _SCFullscreenToSplitToolPerform(CGRect)        ← 主路径，dlsym 导出符号，不用单例
//     -[SCFloatingSceneManager sc_openFrontmost...:]      ← 兜底
//  再由 ScreenCoreDock 的 hook 把新 session 收成侧贴浮窗。
//
//  本插件不包含任何 dock / 布局 / 动画 / 浮窗管理逻辑。
//
//  可调参数（/var/mobile/Library/Preferences/com.voring.screencoreswipe.plist，改完立即生效）：
//    Enabled               BOOL   默认 YES   总开关
//    MinLiftPercent        Real   默认 0.70  触发所需上滑距离（占当前屏高比例）
//    MinLiftPoints         Real   默认 200   上滑距离 pt 下限（与上例取较大者）
//    EndTolerance          Real   默认 1.00  松手复核比例（1.0 = 松手时仍需达到完整阈值）
//    MaxDriftPoints        Real   默认 60    允许的横向漂移上限（pt）
//    TriggerOnCross        BOOL   默认 NO    YES = 越过阈值立刻触发（不等松手）
//    FireBeforeEnd         BOOL   默认 YES   在系统手势收尾前调用（此时 App 仍是前台）
//    ProbeOnly             BOOL   默认 NO    只打日志，不调用 ScreenCore
//    IgnoreWhenFloatExists BOOL   默认 YES   已有浮窗时完全不介入
//    HapticEnabled         BOOL   默认 YES   越过阈值时给一次触感
//    LogVerbose            BOOL   默认 YES   记录每次手势的原始数值
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <AudioToolbox/AudioToolbox.h>
#import <substrate.h>

#pragma mark - 日志

static void SCWLogAppend(NSString *msg) {
    static NSString *path = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *dir = @"/var/mobile/Library/Logs";
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:dir]) {
            [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        }
        NSString *p = [dir stringByAppendingPathComponent:@"ScreenCoreSwipe.log"];
        if (![fm isWritableFileAtPath:dir]) p = @"/tmp/ScreenCoreSwipe.log";
        path = p;
    });
    if (!path) return;
    NSData *data = [[NSString stringWithFormat:@"%@ %@\n", [NSDate date], msg]
        dataUsingEncoding:NSUTF8StringEncoding];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        [data writeToFile:path atomically:YES];
        return;
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
        [fh closeFile];
    } @catch (__unused NSException *e) {}
}

#define SCW_LOG(fmt, ...) do { \
    NSString *_m = [NSString stringWithFormat:fmt, ##__VA_ARGS__]; \
    NSLog(@"[ScreenCoreSwipe] %@", _m); \
    SCWLogAppend(_m); \
} while (0)

#pragma mark - 偏好

static NSString *const kSCWDomain = @"com.voring.screencoreswipe";

static BOOL SCWPrefBool(NSString *key, BOOL fallback) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                    (__bridge CFStringRef)kSCWDomain);
    if (!v) return fallback;
    BOOL result = fallback;
    if (CFGetTypeID(v) == CFBooleanGetTypeID()) {
        result = CFBooleanGetValue((CFBooleanRef)v);
    } else if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        result = [(__bridge NSNumber *)v boolValue];
    }
    CFRelease(v);
    return result;
}

static double SCWPrefDouble(NSString *key, double fallback) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                    (__bridge CFStringRef)kSCWDomain);
    if (!v) return fallback;
    double result = fallback;
    if (CFGetTypeID(v) == CFNumberGetTypeID()) {
        result = [(__bridge NSNumber *)v doubleValue];
    }
    CFRelease(v);
    return result;
}

#pragma mark - ScreenCore 接口（只声明，实现由 ScreenCore.dylib 提供）

@interface SCFloatingSceneManager : NSObject
- (id)activeSession;
- (BOOL)sc_openFrontmostApplicationAsSplitFromSourceRect:(CGRect)rect;
@end

// 运行时取类，不在链接期引用 _OBJC_CLASS_$_SCFloatingSceneManager
static id SCWManager(void) {
    static Class managerClass = Nil;
    static id cached = nil;
    static BOOL resolved = NO;
    if (resolved) return cached;
    resolved = YES;

    managerClass = NSClassFromString(@"SCFloatingSceneManager");
    if (!managerClass) {
        SCW_LOG(@"manager: SCFloatingSceneManager 类不存在");
        return nil;
    }

    // 单例选择子名无法从二进制静态确认（chained fixups），四个常见名都试一遍
    NSArray<NSString *> *names = @[@"sc_sharedManager", @"sharedManager",
                                   @"sharedInstance", @"defaultManager"];
    id (*send)(id, SEL) = (id (*)(id, SEL))objc_msgSend;
    for (NSString *name in names) {
        SEL sel = NSSelectorFromString(name);
        if (![managerClass respondsToSelector:sel]) continue;
        @try {
            cached = send((id)managerClass, sel);
        } @catch (NSException *e) {
            SCW_LOG(@"manager: +%@ threw %@", name, e.reason);
            cached = nil;
        }
        if (cached) {
            SCW_LOG(@"manager: 取到单例，走 +%@", name);
            return cached;
        }
    }
    SCW_LOG(@"manager: 类存在但四个单例选择子都没取到实例");
    return nil;
}

// ScreenCore 导出的 ARC 工具入口：_SCFullscreenToSplitToolPerform(CGRect)
// 不需要单例，和 ARC 菜单点「全屏转ScreenCore分屏」完全同一条路径。
typedef void (*SCWToolFn)(CGRect);

static SCWToolFn SCWTool(void) {
    static SCWToolFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fn = (SCWToolFn)dlsym(RTLD_DEFAULT, "_SCFullscreenToSplitToolPerform");
    });
    return fn;
}

// 只用于日志：此刻 ScreenCore 眼里谁是前台 App
static NSString *SCWFrontmostBundleId(void) {
    id manager = SCWManager();
    if (!manager) return nil;
    @try {
        id driver = [manager valueForKey:@"sceneDriver"];
        if (!driver) return nil;
        id value = [driver valueForKey:@"sc_frontmostApplicationBundleIdentifier"];
        return [value isKindOfClass:[NSString class]] ? (NSString *)value : nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

#pragma mark - SpringBoard 手势接口（只声明，实现由 SpringBoard 提供）

@interface SBFluidSwitcherGestureManager : NSObject
- (BOOL)_shouldBeginBottomEdgePanGesture:(id)gesture;
- (void)_handleSwitcherPanGestureBegan:(UIPanGestureRecognizer *)gesture;
- (void)_handleSwitcherPanGestureChanged:(UIPanGestureRecognizer *)gesture;
- (void)_handleSwitcherPanGestureEnded:(UIPanGestureRecognizer *)gesture;
@end

@interface SBHomeGestureSwitcherModifier : NSObject
- (BOOL)_inMultitaskingForLocation:(NSInteger)location translation:(CGPoint)translation;
- (id)_responseForSBEventGestureEndWithEvent:(id)event finalDestination:(NSInteger *)destination;
- (id)_responseForActivatingFinalDestination:(NSInteger)destination;
@end

#pragma mark - 状态

static BOOL (*orig_shouldBeginBottomEdgePan)(id, SEL, id);
static void (*orig_panBegan)(id, SEL, UIPanGestureRecognizer *);
static void (*orig_panChanged)(id, SEL, UIPanGestureRecognizer *);
static void (*orig_panEnded)(id, SEL, UIPanGestureRecognizer *);
static BOOL (*orig_inMultitasking)(id, SEL, NSInteger, CGPoint);
static id (*orig_eventGestureEndResponse)(id, SEL, id, NSInteger *);
static id (*orig_activatingResponse)(id, SEL, NSInteger);

static BOOL sSystemAllowsBegin = NO;   // 系统自己是否接受了这次底边 pan
static BOOL sArmed = NO;               // 本次手势归我们观察
static BOOL sCrossed = NO;             // 已越过阈值
static BOOL sConsumed = NO;            // 已触发 / 已放弃，避免重复
static CGPoint sStartPoint = {0, 0};
static CGPoint sLastPoint = {0, 0};
static CGFloat sHostHeight = 1.0;
static CFTimeInterval sStartTime = 0;

#pragma mark - 取点 / 高度

static CGPoint SCWPoint(UIGestureRecognizer *gesture) {
    UIView *view = gesture.view;
    if (!view) return CGPointZero;
    CGPoint p = [gesture locationInView:view];
    @try {
        return [view convertPoint:p toCoordinateSpace:UIScreen.mainScreen.fixedCoordinateSpace];
    } @catch (__unused NSException *e) {
        return p;
    }
}

// 当前方向下的屏高：优先用 gesture 所在 window，兜底 UIScreen
static CGFloat SCWHostHeight(UIGestureRecognizer *gesture) {
    UIView *window = gesture.view.window;
    CGFloat h = window ? CGRectGetHeight(window.bounds) : 0.0;
    if (h < 200.0) h = CGRectGetHeight(UIScreen.mainScreen.bounds);
    return MAX(h, 1.0);
}

// 手指上滑的距离：以 translation 为准，横竖屏一致，不依赖坐标空间变换
static CGFloat SCWLift(UIPanGestureRecognizer *gesture) {
    CGPoint translation = [gesture translationInView:gesture.view];
    CGFloat lift = -translation.y;
    return MAX(0.0, lift);
}

#pragma mark - 是否介入

static BOOL SCWEnabled(void) { return SCWPrefBool(@"Enabled", YES); }
static BOOL SCWProbeOnly(void) { return SCWPrefBool(@"ProbeOnly", NO); }

static BOOL SCWShouldArm(void) {
    if (!SCWEnabled()) return NO;

    Class cls = NSClassFromString(@"SCFloatingSceneManager");
    if (!cls) {
        static BOOL warned = NO;
        if (!warned) {
            warned = YES;
            SCW_LOG(@"ScreenCore 未加载（SCFloatingSceneManager 不存在），不介入");
        }
        return NO;
    }

    if (!SCWPrefBool(@"IgnoreWhenFloatExists", YES)) return YES;

    id manager = SCWManager();
    if (!manager) return YES;

    id session = nil;
    @try { session = [manager activeSession]; }
    @catch (__unused NSException *e) {}
    if (session) {
        SCW_LOG(@"已有 active session，放行给系统");
        return NO;
    }
    return YES;
}

static double SCWNeed(double *outPoints, double *outDrift) {
    double percent = SCWPrefDouble(@"MinLiftPercent", 0.70);
    double points = SCWPrefDouble(@"MinLiftPoints", 200.0);
    double drift = SCWPrefDouble(@"MaxDriftPoints", 60.0);
    if (outPoints) *outPoints = points;
    if (outDrift) *outDrift = drift;
    return MAX(percent * sHostHeight, points);
}

#pragma mark - 触发

// 调 ScreenCore 的「全屏转分屏」入口；ScreenCoreDock 会在同一次调用里把新 session 贴到侧边。
// 主路径：dlsym 出 ARC 工具入口 _SCFullscreenToSplitToolPerform（不需要单例）
// 兜底：   manager 的 -sc_openFrontmostApplicationAsSplitFromSourceRect:
static void SCWOpenFrontmost(int attempt) {
    id manager = SCWManager();
    SCWToolFn tool = SCWTool();
    CGRect source = CGRectMake(sLastPoint.x - 2.0, sLastPoint.y - 2.0, 4.0, 4.0);

    id existing = nil;
    if (manager) {
        @try { existing = [manager activeSession]; }
        @catch (__unused NSException *e) {}
    }

    SCW_LOG(@"open attempt=%d: tool=%d manager=%d session=%d frontmost=%@ rect=%@",
            attempt, tool != NULL, manager != nil, existing != nil,
            SCWFrontmostBundleId() ?: @"(nil)", NSStringFromCGRect(source));

    if (!tool && !manager) {
        SCW_LOG(@"open: ARC 工具与 manager 都不可用，放弃");
        return;
    }

    BOOL didSomething = NO;
    if (tool) {
        @try {
            tool(source);
            didSomething = YES;
        } @catch (NSException *e) {
            SCW_LOG(@"open: tool threw %@", e.reason);
        }
    }

    if (!didSomething && manager) {
        @try {
            BOOL ok = [manager sc_openFrontmostApplicationAsSplitFromSourceRect:source];
            SCW_LOG(@"open: manager 兜底 ok=%d", ok);
            didSomething = YES;
        } @catch (NSException *e) {
            SCW_LOG(@"open: manager 兜底 threw %@", e.reason);
        }
    }

    if (!didSomething) return;

    // 结果校验：0.4s 后看有没有新 session（贴边由 ScreenCoreDock 完成，这里只确认建窗）
    if (!manager) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        id session = nil;
        @try { session = [manager activeSession]; }
        @catch (__unused NSException *e) {}
        if (session) {
            SCW_LOG(@"verify: session 已建立");
        } else if (attempt < 2) {
            SCW_LOG(@"verify: 仍无 session，重试 attempt=%d", attempt + 1);
            SCWOpenFrontmost(attempt + 1);
        } else {
            SCW_LOG(@"verify: 三次都没有 session —— 该类入口在此场景下没建窗");
        }
    });
}

static void SCWFire(NSString *reason) {
    if (sConsumed) return;
    sConsumed = YES;

    double needPoints = 0.0, maxDrift = 0.0;
    double need = SCWNeed(&needPoints, &maxDrift);
    SCW_LOG(@"fire(%@): hostH=%.0f need=%.0f drift=%.0f duration=%.3fs probeOnly=%d",
            reason, sHostHeight, need, fabs(sLastPoint.x - sStartPoint.x),
            CACurrentMediaTime() - sStartTime, SCWProbeOnly());

    if (SCWProbeOnly()) {
        SCW_LOG(@"probeOnly=1，不调用 ScreenCore");
        return;
    }
    SCWOpenFrontmost(0);
}

static void SCWCrossedFeedback(void) {
    if (!SCWPrefBool(@"HapticEnabled", YES)) return;
    AudioServicesPlaySystemSound(1519);   // peek 触感
}

#pragma mark - 手势 hook（照 gracesplit）

static BOOL hook_shouldBeginBottomEdgePan(id self, SEL _cmd, id gesture) {
    BOOL result = orig_shouldBeginBottomEdgePan(self, _cmd, gesture);
    sSystemAllowsBegin = result;
    return result;
}

static void hook_panBegan(id self, SEL _cmd, UIPanGestureRecognizer *gesture) {
    sArmed = NO;
    sCrossed = NO;
    sConsumed = NO;

    @try {
        if (sSystemAllowsBegin && SCWShouldArm()) {
            sStartPoint = SCWPoint(gesture);
            sLastPoint = sStartPoint;
            sHostHeight = SCWHostHeight(gesture);
            sStartTime = CACurrentMediaTime();
            sArmed = YES;
            if (SCWPrefBool(@"LogVerbose", YES)) {
                SCW_LOG(@"pan began point=%.0f,%.0f hostH=%.0f", sStartPoint.x, sStartPoint.y, sHostHeight);
            }
        }
    } @catch (NSException *e) {
        SCW_LOG(@"began threw %@", e.reason);
        sArmed = NO;
    }

    orig_panBegan(self, _cmd, gesture);
}

static void hook_panChanged(id self, SEL _cmd, UIPanGestureRecognizer *gesture) {
    @try {
        if (sArmed && !sConsumed) {
            sLastPoint = SCWPoint(gesture);

            CGFloat lift = SCWLift(gesture);
            CGFloat drift = fabs(sLastPoint.x - sStartPoint.x);
            double needPoints = 0.0, maxDrift = 0.0;
            double need = SCWNeed(&needPoints, &maxDrift);

            if (!sCrossed && lift >= need && drift <= maxDrift) {
                sCrossed = YES;
                SCW_LOG(@"crossed: lift=%.0f need=%.0f (%.1f%% of hostH) drift=%.0f",
                        lift, need, sHostHeight > 0 ? lift / sHostHeight * 100.0 : 0.0, drift);
                SCWCrossedFeedback();
                if (SCWPrefBool(@"TriggerOnCross", NO)) {
                    SCWFire(@"onCross");
                }
            } else if (sCrossed && lift < need * 0.6) {
                sCrossed = NO;
                SCW_LOG(@"back below threshold: lift=%.0f -> 取消", lift);
            } else if (SCWPrefBool(@"LogVerbose", YES) && lift > 20.0) {
                SCW_LOG(@"tracking lift=%.0f/%.0f drift=%.0f", lift, need, drift);
            }
        }
    } @catch (NSException *e) {
        SCW_LOG(@"changed threw %@", e.reason);
    }

    orig_panChanged(self, _cmd, gesture);
}

static void hook_panEnded(id self, SEL _cmd, UIPanGestureRecognizer *gesture) {
    BOOL shouldFire = NO;
    @try {
        if (sArmed && sCrossed && !sConsumed) {
            sLastPoint = SCWPoint(gesture);
            CGFloat lift = SCWLift(gesture);
            CGFloat drift = fabs(sLastPoint.x - sStartPoint.x);
            double needPoints = 0.0, maxDrift = 0.0;
            double need = SCWNeed(&needPoints, &maxDrift);
            // 松手复核：EndTolerance 默认 1.0，即松手时仍须达到完整阈值（不折算）
            double tol = SCWPrefDouble(@"EndTolerance", 1.0);
            if (tol < 0.5) tol = 0.5;
            if (tol > 1.0) tol = 1.0;
            if (lift >= need * tol && drift <= maxDrift * 2.0) {
                shouldFire = YES;
            } else {
                SCW_LOG(@"ended below threshold: lift=%.0f need=%.0f(×%.2f) drift=%.0f -> 不触发",
                        lift, need, tol, drift);
                sConsumed = YES;
            }
        }
    } @catch (NSException *e) {
        SCW_LOG(@"ended threw %@", e.reason);
    }

    // FireBeforeEnd=YES（默认）：在系统收尾前调用。此刻 App 还是前台，
    // sc_frontmostApplicationBundleIdentifier 才取得到；收尾之后它已经变成卡片了。
    if (shouldFire && SCWPrefBool(@"FireBeforeEnd", YES)) {
        SCWFire(@"beforeEnd");
    }

    orig_panEnded(self, _cmd, gesture);
    sArmed = NO;

    if (shouldFire && !SCWPrefBool(@"FireBeforeEnd", YES)) {
        SCWFire(@"afterEnd");
    }
}

static BOOL hook_inMultitasking(id self, SEL _cmd, NSInteger location, CGPoint translation) {
    // 照 gracesplit：接管中的上滑不让系统转成多任务
    if (sArmed && sCrossed) return NO;
    return orig_inMultitasking(self, _cmd, location, translation);
}

static id hook_eventGestureEndResponse(id self, SEL _cmd, id event, NSInteger *destination) {
    // gracesplit 里这条是纯透传，保持一致（不干预 finalDestination 指针）
    return orig_eventGestureEndResponse(self, _cmd, event, destination);
}

static id hook_activatingResponse(id self, SEL _cmd, NSInteger destination) {
    // 照 gracesplit：接管中把"激活 App"（3）改成别的去向（4），不让 App 抢回全屏
    if (sArmed && sCrossed && destination == 3) {
        destination = 4;
    }
    return orig_activatingResponse(self, _cmd, destination);
}

#pragma mark - 安装

static void SCWInstallHooks(int attempt) {
    Class gestureClass = NSClassFromString(@"SBFluidSwitcherGestureManager");
    if (!gestureClass) {
        if (attempt >= 40) {
            SCW_LOG(@"SBFluidSwitcherGestureManager 不存在，放弃安装（系统版本不支持）");
            return;
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            SCWInstallHooks(attempt + 1);
        });
        return;
    }

    BOOL hasBegan = [gestureClass instancesRespondToSelector:@selector(_handleSwitcherPanGestureBegan:)];
    BOOL hasChanged = [gestureClass instancesRespondToSelector:@selector(_handleSwitcherPanGestureChanged:)];
    BOOL hasEnded = [gestureClass instancesRespondToSelector:@selector(_handleSwitcherPanGestureEnded:)];
    BOOL hasShouldBegin = [gestureClass instancesRespondToSelector:@selector(_shouldBeginBottomEdgePanGesture:)];
    SCW_LOG(@"probe %@: began=%d changed=%d ended=%d shouldBegin=%d",
            NSStringFromClass(gestureClass), hasBegan, hasChanged, hasEnded, hasShouldBegin);

    if (!hasBegan || !hasChanged || !hasEnded) {
        SCW_LOG(@"关键手势方法缺失，不安装（系统上滑保持原样）");
        return;
    }

    MSHookMessageEx(gestureClass, @selector(_handleSwitcherPanGestureBegan:),
                    (IMP)hook_panBegan, (IMP *)&orig_panBegan);
    MSHookMessageEx(gestureClass, @selector(_handleSwitcherPanGestureChanged:),
                    (IMP)hook_panChanged, (IMP *)&orig_panChanged);
    MSHookMessageEx(gestureClass, @selector(_handleSwitcherPanGestureEnded:),
                    (IMP)hook_panEnded, (IMP *)&orig_panEnded);

    if (hasShouldBegin) {
        MSHookMessageEx(gestureClass, @selector(_shouldBeginBottomEdgePanGesture:),
                        (IMP)hook_shouldBeginBottomEdgePan, (IMP *)&orig_shouldBeginBottomEdgePan);
    } else {
        sSystemAllowsBegin = YES;   // 没有这个入口就按"系统允许"处理
    }

    Class modifierClass = NSClassFromString(@"SBHomeGestureSwitcherModifier");
    BOOL hasInMultitasking =
        [modifierClass instancesRespondToSelector:@selector(_inMultitaskingForLocation:translation:)];
    BOOL hasEventEnd = [modifierClass instancesRespondToSelector:
                            @selector(_responseForSBEventGestureEndWithEvent:finalDestination:)];
    BOOL hasActivating =
        [modifierClass instancesRespondToSelector:@selector(_responseForActivatingFinalDestination:)];
    SCW_LOG(@"probe %@: inMultitasking=%d eventEnd=%d activating=%d",
            modifierClass ? NSStringFromClass(modifierClass) : @"(nil)",
            hasInMultitasking, hasEventEnd, hasActivating);

    if (hasInMultitasking) {
        MSHookMessageEx(modifierClass, @selector(_inMultitaskingForLocation:translation:),
                        (IMP)hook_inMultitasking, (IMP *)&orig_inMultitasking);
    }
    if (hasEventEnd) {
        MSHookMessageEx(modifierClass,
                        @selector(_responseForSBEventGestureEndWithEvent:finalDestination:),
                        (IMP)hook_eventGestureEndResponse, (IMP *)&orig_eventGestureEndResponse);
    }
    if (hasActivating) {
        MSHookMessageEx(modifierClass, @selector(_responseForActivatingFinalDestination:),
                        (IMP)hook_activatingResponse, (IMP *)&orig_activatingResponse);
    }

    SCW_LOG(@"hooks installed: pan(3) shouldBegin=%d modifier(inMT=%d end=%d activating=%d)",
            hasShouldBegin, hasInMultitasking, hasEventEnd, hasActivating);
}

__attribute__((constructor)) static void SCWInit(void) {
    @autoreleasepool {
        SCW_LOG(@"v0.1.2 loaded in %@ (enabled=%d probeOnly=%d)",
                [[NSProcessInfo processInfo] processName], SCWEnabled(), SCWProbeOnly());
        SCWInstallHooks(0);
    }
}
