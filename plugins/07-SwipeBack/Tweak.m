/* ============================================================================
 * SwipeBack — 全屏滑动返回手势插件（无 Substrate / 无越狱依赖版）
 * ----------------------------------------------------------------------------
 * 解决的问题：很多 App 进入深层页面后只能点左上角返回按钮，手指滑动没有反应。
 * 本插件注入后，任意页面都支持：
 *   · 屏幕任意位置「从左往右」滑动 → 跟手式返回上一页（复用系统交互式转场）
 *   · 屏幕任意位置「从右往左」快速滑动 → 返回上一页
 *   · 模态弹窗「从上往下」滑动 → 关闭弹窗
 *   · 内嵌网页 WKWebView → 左右滑动前进 / 后退
 *   · 可选：TabBar 根页面左右滑动切换标签
 *
 * 配置：网站注入时写入 SwipeBackConfig.json 到 App 根目录，运行时读取。
 * 编译：Xcode iOS SDK + clang（见 Makefile），产物 arm64 自包含 dylib。
 * ========================================================================== */

#import <UIKit/UIKit.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/runtime.h>
#import <math.h>
#import "../Hooking.h"

#pragma mark - 默认配置

#define SB_DEF_ENABLE          YES
#define SB_DEF_FULLSCREEN      YES
#define SB_DEF_SWIPE_LEFT      YES
#define SB_DEF_SWIPE_RIGHT     YES
#define SB_DEF_WEB             YES
#define SB_DEF_DISMISS_MODAL   YES
#define SB_DEF_TAB_SWIPE       NO
#define SB_DEF_HAPTIC          YES
#define SB_DEF_EDGE_WIDTH      0.0

static BOOL    gEnable        = SB_DEF_ENABLE;
static BOOL    gFullscreen    = SB_DEF_FULLSCREEN;
static BOOL    gSwipeLeft     = SB_DEF_SWIPE_LEFT;
static BOOL    gSwipeRight    = SB_DEF_SWIPE_RIGHT;
static BOOL    gWebGesture    = SB_DEF_WEB;
static BOOL    gDismissModal  = SB_DEF_DISMISS_MODAL;
static BOOL    gTabSwipe      = SB_DEF_TAB_SWIPE;
static BOOL    gHaptic        = SB_DEF_HAPTIC;
static CGFloat gEdgeWidth     = SB_DEF_EDGE_WIDTH;
static NSArray *gExclude      = nil;

static const NSInteger kTagFullscreenPan = 1001;
static const NSInteger kTagLeftSwipe     = 1002;
static const NSInteger kTagTabSwipe      = 1003;

static const void *kSBNavDone   = &kSBNavDone;
static const void *kSBNavDel    = &kSBNavDel;
static const void *kSBNavPan    = &kSBNavPan;
static const void *kSBNavSwipe  = &kSBNavSwipe;
static const void *kSBTabDone   = &kSBTabDone;
static const void *kSBTabDel    = &kSBTabDel;
static const void *kSBTabSwipe  = &kSBTabSwipe;
static const void *kSBModalDone = &kSBModalDone;
static const void *kSBModalPan  = &kSBModalPan;
static const void *kSBHandlerKey= &kSBHandlerKey;
static const void *kSBTagKey     = &kSBTagKey;

/* UIGestureRecognizer 本身没有 tag，用关联对象补一个 */
@interface UIGestureRecognizer (SBTag)
@property (nonatomic, assign) NSInteger sbTag;
@end
@implementation UIGestureRecognizer (SBTag)
- (NSInteger)sbTag { return [objc_getAssociatedObject(self, kSBTagKey) integerValue]; }
- (void)setSbTag:(NSInteger)t { objc_setAssociatedObject(self, kSBTagKey, @(t), OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
@end

#pragma mark - 小工具

static void SBHaptic(void) {
    if (!gHaptic) return;
    AudioServicesPlaySystemSound(1519);
}

static BOOL SBExcluded(UIViewController *vc) {
    if (!vc || gExclude.count == 0) return NO;
    NSString *cls = NSStringFromClass([vc class]);
    for (id item in gExclude) {
        if (![item isKindOfClass:[NSString class]]) continue;
        NSString *want = (NSString *)item;
        if (want.length == 0) continue;
        if ([cls isEqualToString:want]) return YES;
        if ([cls rangeOfString:want options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

static BOOL SBIsWKWebViewClass(Class cls) {
    if (!cls) return NO;
    static Class wk = Nil;
    static BOOL probed = NO;
    if (!probed) { probed = YES; wk = NSClassFromString(@"WKWebView"); }
    return wk ? [cls isKindOfClass:wk] : NO;
}

/* 取系统返回手势内部的 target（_UINavigationInteractiveTransition），
 * 用于把它的 handleNavigationTransition: 复用到我们自己的全屏 pan 上。
 * KVC 取私有属性，失败返回 nil，调用方降级处理。 */
static id SBInternalTarget(UIGestureRecognizer *g) {
    if (!g) return nil;
    @try {
        id targets = [g valueForKey:@"targets"];
        if ([targets isKindOfClass:[NSArray class]]) {
            for (id t in (NSArray *)targets) {
                @try {
                    id target = [t valueForKey:@"target"];
                    if (target) return target;
                } @catch (NSException *e) { }
            }
        }
    } @catch (NSException *e) { }
    return nil;
}

static UIWindow *SBKeyWindow(void) {
    UIWindow *win = nil;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.isKeyWindow) { win = w; break; }
            }
            if (win) break;
        }
    }
    if (!win) win = [[UIApplication sharedApplication] keyWindow];
    return win;
}

static UIViewController *SBTopViewController(void) {
    UIViewController *vc = SBKeyWindow().rootViewController;
    int guard = 0;
    while (vc.presentedViewController && guard++ < 8) vc = vc.presentedViewController;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        vc = ((UINavigationController *)vc).topViewController;
    } else if ([vc isKindOfClass:[UITabBarController class]]) {
        vc = ((UITabBarController *)vc).selectedViewController;
    }
    return vc;
}

#pragma mark - 手势代理

@interface SBGestureDelegate : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UINavigationController *nav;
@end

@implementation SBGestureDelegate

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (![g isKindOfClass:[UIPanGestureRecognizer class]] &&
        ![g isKindOfClass:[UISwipeGestureRecognizer class]]) {
        return YES;
    }

    /* TabBar 切换手势走另一套判断 */
    if (g.sbTag == kTagTabSwipe) {
        UITabBarController *tab = (UITabBarController *)g.view.nextResponder;
        if (![tab isKindOfClass:[UITabBarController class]]) {
            UIResponder *r = g.view.nextResponder;
            while (r && ![r isKindOfClass:[UITabBarController class]]) r = r.nextResponder;
            tab = (UITabBarController *)r;
        }
        return tab && tab.viewControllers.count > 1;
    }

    UINavigationController *nav = self.nav;
    if (!nav) return NO;
    if (nav.viewControllers.count <= 1) return NO;
    if (SBExcluded(nav.topViewController)) return NO;

    if ([g isKindOfClass:[UISwipeGestureRecognizer class]]) {
        UISwipeGestureRecognizer *sw = (UISwipeGestureRecognizer *)g;
        if (sw.direction == UISwipeGestureRecognizerDirectionLeft) return gSwipeLeft;
        return NO;
    }

    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)g;
    CGPoint v = [pan velocityInView:pan.view];
    /* 横向位移必须明显大于纵向，避免和上下滚动抢 */
    if (fabs(v.x) < fabs(v.y) * 1.2) return NO;
    if (pan.sbTag == kTagFullscreenPan) return gSwipeRight && v.x > 0;
    /* tag 0 = 系统自带的 UIScreenEdgePanGestureRecognizer，放行 */
    if (pan.sbTag == 0) return YES;
    return NO;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    UIView *v = touch.view;
    if (!v) return YES;

    /* 边缘宽度限制（0 = 全屏） */
    if (gEdgeWidth > 0.5) {
        CGPoint p = [touch locationInView:g.view];
        if (p.x > gEdgeWidth) return NO;
    }

    /* 按钮、开关、输入框不抢 */
    if ([v isKindOfClass:[UIControl class]]) return NO;
    if ([v isKindOfClass:[UITextField class]] || [v isKindOfClass:[UITextView class]]) return NO;

    /* 可横向滚动的容器（轮播、横向列表）不抢；WKWebView 内部放行 */
    UIView *p = v;
    int depth = 0;
    while (p && depth++ < 14) {
        if ([p isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)p;
            BOOL inWeb = NO;
            if (NSClassFromString(@"WKWebView")) {
                UIView *sp = sv.superview;
                int d2 = 0;
                while (sp && d2++ < 4) {
                    if (SBIsWKWebViewClass([sp class])) { inWeb = YES; break; }
                    sp = sp.superview;
                }
            }
            if (!inWeb) {
                if (sv.contentSize.width > sv.bounds.size.width + 4) return NO;
                if (sv.contentOffset.x > 1) return NO;
            }
        }
        p = p.superview;
    }
    return YES;
}

/* 不与页面内滚动视图同时识别，避免滑动列表时被 pop */
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)other {
    return NO;
}

@end

#pragma mark - 左滑处理器

@interface SBSwipeHandler : NSObject
@property (nonatomic, weak) UINavigationController *nav;
@end

@implementation SBSwipeHandler

- (void)handleLeftSwipe:(UISwipeGestureRecognizer *)g {
    UINavigationController *nav = self.nav;
    if (!nav) return;
    if (nav.viewControllers.count <= 1) return;
    if (SBExcluded(nav.topViewController)) return;
    [nav popViewControllerAnimated:YES];
    SBHaptic();
}

@end

#pragma mark - TabBar 切换处理器

@interface SBTabHandler : NSObject
@property (nonatomic, weak) UITabBarController *tab;
@end

@implementation SBTabHandler

- (void)handleTabSwipe:(UISwipeGestureRecognizer *)g {
    UITabBarController *tab = self.tab;
    if (!tab || tab.viewControllers.count <= 1) return;
    NSInteger idx = tab.selectedIndex;
    if (g.direction == UISwipeGestureRecognizerDirectionLeft) idx++;
    else idx--;
    if (idx < 0) idx = tab.viewControllers.count - 1;
    if (idx >= (NSInteger)tab.viewControllers.count) idx = 0;
    if (idx == tab.selectedIndex) return;
    [tab setSelectedIndex:idx];
    SBHaptic();
}

@end

#pragma mark - 模态弹窗下滑关闭

@interface SBModalHandler : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UIViewController *vc;
@end

@implementation SBModalHandler

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)g;
    CGPoint v = [pan velocityInView:pan.view];
    return fabs(v.y) > fabs(v.x) * 1.2 && v.y > 0;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    UIView *v = touch.view;
    if ([v isKindOfClass:[UIControl class]]) return NO;
    if ([v isKindOfClass:[UITextField class]] || [v isKindOfClass:[UITextView class]]) return NO;
    /* 可纵向滚动的列表交给它自己，避免下拉列表时误关弹窗 */
    UIView *p = v;
    int depth = 0;
    while (p && depth++ < 12) {
        if ([p isKindOfClass:[UIScrollView class]]) {
            UIScrollView *sv = (UIScrollView *)p;
            if (sv.contentSize.height > sv.bounds.size.height + 4) return NO;
        }
        p = p.superview;
    }
    return YES;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    UIViewController *vc = self.vc;
    if (!vc) return;
    UIView *view = vc.view;
    CGPoint t = [pan translationInView:view];
    CGPoint v = [pan velocityInView:view];

    if (pan.state == UIGestureRecognizerStateChanged) {
        if (t.y > 0) view.transform = CGAffineTransformMakeTranslation(0, t.y);
    } else if (pan.state == UIGestureRecognizerStateEnded ||
               pan.state == UIGestureRecognizerStateCancelled) {
        BOOL far = t.y > view.bounds.size.height * 0.22;
        BOOL fast = v.y > 900;
        if (far || fast) {
            SBHaptic();
            [vc dismissViewControllerAnimated:YES completion:nil];
        } else {
            [UIView animateWithDuration:0.22 animations:^{
                view.transform = CGAffineTransformIdentity;
            }];
        }
    }
}

@end

#pragma mark - 装配：导航控制器

static void SBSetupNav(UINavigationController *nav);

static void SBWalk(UIViewController *vc, int depth) {
    if (!vc || depth > 8) return;
    if ([vc isKindOfClass:[UINavigationController class]]) {
        SBSetupNav((UINavigationController *)vc);
    }
    if ([vc isKindOfClass:[UITabBarController class]]) {
        UITabBarController *tab = (UITabBarController *)vc;
        for (UIViewController *c in tab.viewControllers) SBWalk(c, depth + 1);
    }
    for (UIViewController *c in vc.childViewControllers) SBWalk(c, depth + 1);
    if (vc.presentedViewController) SBWalk(vc.presentedViewController, depth + 1);
}

static void SBSetupNav(UINavigationController *nav) {
    if (!gEnable || !nav) return;
    if (objc_getAssociatedObject(nav, kSBNavDone)) return;
    objc_setAssociatedObject(nav, kSBNavDone, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    SBGestureDelegate *del = [SBGestureDelegate new];
    del.nav = nav;
    objc_setAssociatedObject(nav, kSBNavDel, del, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    UIGestureRecognizer *sys = nav.interactivePopGestureRecognizer;
    if (sys) {
        /* 系统手势默认只在非根页面可用；换掉 delegate 让任意层级都能滑 */
        sys.delegate = del;
        sys.enabled = YES;
    }

    /* 全屏「从左往右」返回：复制系统转场的 target/action，动画与系统一致 */
    if (gFullscreen && gSwipeRight && sys && nav.view) {
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:nil action:NULL];
        pan.sbTag = kTagFullscreenPan;
        pan.maximumNumberOfTouches = 1;
        pan.delegate = del;

        id internal = SBInternalTarget(sys);
        SEL act = NSSelectorFromString(@"handleNavigationTransition:");
        BOOL copied = NO;
        if (internal && [internal respondsToSelector:act]) {
            [pan addTarget:internal action:act];
            copied = YES;
        }
        if (copied) {
            [nav.view addGestureRecognizer:pan];
            objc_setAssociatedObject(nav, kSBNavPan, pan, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            sys.enabled = NO;   /* 全屏手势接管，避免双触发 */
        }
    }

    /* 「从右往左」快速滑动返回 */
    if (gSwipeLeft && nav.view) {
        SBSwipeHandler *h = [SBSwipeHandler new];
        h.nav = nav;
        UISwipeGestureRecognizer *sw = [[UISwipeGestureRecognizer alloc] initWithTarget:h
                                                                               action:@selector(handleLeftSwipe:)];
        sw.direction = UISwipeGestureRecognizerDirectionLeft;
        sw.sbTag = kTagLeftSwipe;
        sw.delegate = del;
        sw.numberOfTouchesRequired = 1;
        [nav.view addGestureRecognizer:sw];
        objc_setAssociatedObject(nav, kSBNavSwipe, sw, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        /* handler 需要被持有，否则 target 释放后手势失效 */
        objc_setAssociatedObject(sw, kSBHandlerKey, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

#pragma mark - 装配：TabBar

static void SBSetupTab(UITabBarController *tab) {
    if (!gEnable || !gTabSwipe || !tab) return;
    if (objc_getAssociatedObject(tab, kSBTabDone)) return;
    objc_setAssociatedObject(tab, kSBTabDone, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    SBGestureDelegate *del = [SBGestureDelegate new];
    objc_setAssociatedObject(tab, kSBTabDel, del, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    SBTabHandler *h = [SBTabHandler new];
    h.tab = tab;

    for (NSNumber *dir in @[@(UISwipeGestureRecognizerDirectionLeft),
                            @(UISwipeGestureRecognizerDirectionRight)]) {
        UISwipeGestureRecognizer *sw = [[UISwipeGestureRecognizer alloc] initWithTarget:h
                                                                               action:@selector(handleTabSwipe:)];
        sw.direction = (UISwipeGestureRecognizerDirection)dir.integerValue;
        sw.sbTag = kTagTabSwipe;
        sw.delegate = del;
        [tab.view addGestureRecognizer:sw];
        objc_setAssociatedObject(sw, kSBHandlerKey, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(tab, kSBTabSwipe, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - 装配：模态弹窗

static void SBSetupModal(UIViewController *vc) {
    if (!gEnable || !gDismissModal || !vc || !vc.view) return;
    if (objc_getAssociatedObject(vc, kSBModalDone)) return;
    objc_setAssociatedObject(vc, kSBModalDone, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    /* 系统 pageSheet 自带下滑关闭，不重复加 */
    UIModalPresentationStyle style = vc.modalPresentationStyle;
    if (style == UIModalPresentationPageSheet || style == UIModalPresentationFormSheet) return;

    SBModalHandler *h = [SBModalHandler new];
    h.vc = vc;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:h action:@selector(handlePan:)];
    pan.maximumNumberOfTouches = 1;
    pan.delegate = h;
    [vc.view addGestureRecognizer:pan];
    objc_setAssociatedObject(vc, kSBModalPan, pan, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(pan, kSBHandlerKey, h, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - Hook: UINavigationController

static IMP gOrigNavViewDidLoad = NULL;
static IMP gOrigNavPush        = NULL;

static void SBHookNavViewDidLoad(id self, SEL _cmd) {
    if (gOrigNavViewDidLoad) ((void (*)(id, SEL))gOrigNavViewDidLoad)(self, _cmd);
    SBSetupNav((UINavigationController *)self);
}

static void SBHookNavPush(id self, SEL _cmd, UIViewController *vc, BOOL animated) {
    if (gOrigNavPush) ((void (*)(id, SEL, UIViewController *, BOOL))gOrigNavPush)(self, _cmd, vc, animated);
    SBSetupNav((UINavigationController *)self);
}

#pragma mark - Hook: UIViewController present

static IMP gOrigPresent = NULL;

static void SBHookPresent(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    if (gOrigPresent) {
        ((void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))gOrigPresent)(self, _cmd, vc, animated, completion);
    }
    if (!gDismissModal || !vc) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        SBSetupModal(vc);
        SBWalk(vc, 0);
    });
}

#pragma mark - Hook: UIView didMoveToWindow（WebView 手势 + 新视图扫描）

static IMP gOrigDidMoveToWindow = NULL;

static void SBHookDidMoveToWindow(id self, SEL _cmd) {
    if (gOrigDidMoveToWindow) ((void (*)(id, SEL))gOrigDidMoveToWindow)(self, _cmd);

    /* WKWebView 开启左右滑动前进后退 */
    if (gWebGesture && self && SBIsWKWebViewClass([self class])) {
        @try {
            [self setValue:@YES forKey:@"allowsBackForwardNavigationGestures"];
        } @catch (NSException *e) { }
    }

    /* 新窗口出现时补装导航手势（部分 App 不走 viewDidLoad 时机） */
    if (!gEnable || ![self isKindOfClass:[UIWindow class]]) return;
    UIWindow *win = (UIWindow *)self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        SBWalk(win.rootViewController, 0);
    });
}

#pragma mark - 启动扫描

static void SBScanAll(void) {
    if (!gEnable) return;
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        SBWalk(w.rootViewController, 0);
    }
    SBWalk(SBKeyWindow().rootViewController, 0);
}

#pragma mark - 配置读取

static void SBLoadConfig(void) {
    NSString *path = ABFindConfigJSON(@"SwipeBackConfig");
    if (!path) return;
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return;
    NSDictionary *cfg = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![cfg isKindOfClass:[NSDictionary class]]) return;

    if (cfg[@"enable"] != nil)          gEnable       = [cfg[@"enable"] boolValue];
    if (cfg[@"fullscreen"] != nil)      gFullscreen   = [cfg[@"fullscreen"] boolValue];
    if (cfg[@"swipe_left_back"] != nil) gSwipeLeft    = [cfg[@"swipe_left_back"] boolValue];
    if (cfg[@"swipe_right_back"] != nil)gSwipeRight   = [cfg[@"swipe_right_back"] boolValue];
    if (cfg[@"webview_gesture"] != nil) gWebGesture   = [cfg[@"webview_gesture"] boolValue];
    if (cfg[@"dismiss_modal"] != nil)   gDismissModal = [cfg[@"dismiss_modal"] boolValue];
    if (cfg[@"tab_swipe"] != nil)       gTabSwipe     = [cfg[@"tab_swipe"] boolValue];
    if (cfg[@"haptic"] != nil)          gHaptic       = [cfg[@"haptic"] boolValue];
    if (cfg[@"edge_width"] != nil)      gEdgeWidth    = [cfg[@"edge_width"] doubleValue];
    id ex = cfg[@"exclude_classes"];
    if ([ex isKindOfClass:[NSArray class]]) {
        gExclude = ex;
    } else if ([ex isKindOfClass:[NSString class]] && [(NSString *)ex length]) {
        /* 网站面板按逗号分隔下发，这里拆成数组 */
        NSMutableArray *arr = [NSMutableArray array];
        for (NSString *part in [(NSString *)ex componentsSeparatedByString:@","]) {
            NSString *t = [part stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if (t.length) [arr addObject:t];
        }
        gExclude = arr.count ? arr : nil;
    }

    /* 关闭全屏手势时，右滑交回系统边缘手势，保证仍可返回 */
    if (!gFullscreen) gSwipeRight = NO;
}

#pragma mark - 入口

__attribute__((constructor)) static void SwipeBackInit(void) {
    @autoreleasepool {
        SBLoadConfig();
        if (!gEnable) return;

        HKRegisterInstance("UINavigationController", "viewDidLoad",
                           (IMP)SBHookNavViewDidLoad, "v@:", &gOrigNavViewDidLoad);
        HKRegisterInstance("UINavigationController", "pushViewController:animated:",
                           (IMP)SBHookNavPush, "v@:@@B", &gOrigNavPush);
        HKRegisterInstance("UIViewController", "presentViewController:animated:completion:",
                           (IMP)SBHookPresent, "v@:@@B@?", &gOrigPresent);
        HKRegisterInstance("UIView", "didMoveToWindow",
                           (IMP)SBHookDidMoveToWindow, "v@:", &gOrigDidMoveToWindow);

        /* 启动后分三个时间点扫描，覆盖冷启动 / 热启动 / 延迟建栈 */
        for (NSNumber *delay in @[@0.6, @1.5, @3.0]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                          (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                          dispatch_get_main_queue(), ^{
                SBScanAll();
                /* 顺带装 TabBar 手势 */
                if (gTabSwipe) {
                    for (UIWindow *w in [UIApplication sharedApplication].windows) {
                        if ([w.rootViewController isKindOfClass:[UITabBarController class]]) {
                            SBSetupTab((UITabBarController *)w.rootViewController);
                        }
                    }
                }
            });
        }
    }
}
