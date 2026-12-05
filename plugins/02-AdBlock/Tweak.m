/* ============================================================================
 * AdBlock 大全 — 全平台去广告插件（自包含 Objective-C dylib）
 * ----------------------------------------------------------------------------
 * 由 Tweak.xm.orig 改写而来，功能完全一致：
 *  1. 运行时读取 IPA 内的 AdBlockConfig.json，可按 App 单独配置
 *  2. 覆盖 AdMob / 穿山甲 / 优量汇 / 百度 / 快手 / Mintegral / Inmobi /
 *     Facebook / AppLovin / Vungle / Sigmob / 360 等广告 SDK
 *  3. 三层拦截：广告视图不显示 + 广告请求不发出 + WebView 广告 URL 不加载
 *  4. 自定义关键词：类名 / URL 关键词可后台追加，无需重编译
 *
 * 纯 Objective-C runtime hook，不依赖 Substrate / 越狱环境。
 * 编译：make（Xcode iOS SDK + clang），输出 AdBlock.dylib
 * ========================================================================== */

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <dispatch/dispatch.h>
#import "../Hooking.h"

/* ---------- 运行时配置 ---------- */
static BOOL kAdLog = NO;
static BOOL kBlockView = YES;
static BOOL kBlockRequest = YES;
static BOOL kBlockSplash = YES;
static BOOL kBlockReward = YES;
static BOOL kBlockWeb = YES;
static NSArray *kClassKeywords = nil;
static NSArray *kUrlKeywords = nil;

#define ADLOG(fmt, ...) do { if (kAdLog) NSLog(@"[AdBlock] " fmt, ##__VA_ARGS__); } while(0)

static NSArray *ABArray(id v, NSArray *def) {
    if ([v isKindOfClass:[NSArray class]]) return (NSArray *)v;
    if ([v isKindOfClass:[NSString class]]) {
        return [(NSString *)v componentsSeparatedByString:@","];
    }
    return def;
}

static BOOL ABMatch(NSString *s, NSArray *keywords) {
    if (s.length == 0) return NO;
    NSString *lower = [s lowercaseString];
    for (id k in keywords) {
        if (![k isKindOfClass:[NSString class]]) continue;
        NSString *kw = [(NSString *)k lowercaseString];
        if (kw.length && [lower rangeOfString:kw].location != NSNotFound) return YES;
    }
    return NO;
}

static NSString *const kAdBlankURL = @"about:blank";

static NSURLRequest *ABBlankRequest(void) {
    return [NSURLRequest requestWithURL:[NSURL URLWithString:kAdBlankURL]];
}

static BOOL ABIsAdURL(id urlObj) {
    if (!urlObj) return NO;
    NSString *s = nil;
    if ([urlObj isKindOfClass:[NSURL class]]) s = [(NSURL *)urlObj absoluteString];
    else if ([urlObj isKindOfClass:[NSString class]]) s = (NSString *)urlObj;
    else if ([urlObj isKindOfClass:[NSURLRequest class]]) s = [(NSURLRequest *)urlObj URL].absoluteString;
    if (!s) return NO;
    if (!kBlockRequest && !kBlockWeb) return NO;
    return ABMatch(s, kUrlKeywords);
}

static BOOL ABIsAdViewName(NSString *cn) {
    if (cn.length == 0) return NO;
    return ABMatch(cn, kClassKeywords);
}

static BOOL ABShouldHideAdView(id view) {
    if (!kBlockView || ![view isKindOfClass:[UIView class]]) return NO;
    NSString *cn = NSStringFromClass([view class]);
    if (!ABIsAdViewName(cn)) return NO;
    ADLOG(@"拦截广告视图 %@", cn);
    return YES;
}

/* ---------- 配置初始化 ---------- */
static void ABLoadConfig(void) {
    @autoreleasepool {
        NSArray *defClass = @[
            @"gadbannerview", @"gadinterstitial", @"gadrewarded", @"gadnativead",
            @"bunativeexpress", @"bubannerad", @"bufullscreenvideo", @"bungsplash",
            @"gdtunifiedbanner", @"gdtunifiedinterstitial", @"gdtnativeexpress",
            @"gdtrewardvideo", @"gdtsplash", @"baidumobad", @"baiduad",
            @"mtgbanner", @"mtginterstitial", @"mtgreward", @"mtgsplash",
            @"imbanner", @"iminterstitial", @"imnative", @"imrewarded",
            @"fbadview", @"fbinterstitial", @"fbrewarded", @"fbnativead",
            @"aladview", @"alinterstitial", @"alrewarded", @"vunglead",
            @"windbanner", @"windinterstitial", @"kadbanner", @"ksadsplash",
            @"qadview", @"adview", @"bannerad", @"splashad", @"interstitialad",
            @"rewardedvideoad", @"nativeexpressad", @"adsdk", @"advertisement",
            @"adservice", @"adsplash", @"adpopup"
        ];
        NSArray *defUrl = @[
            @"admob", @"googleadservices", @"googlesyndication", @"doubleclick",
            @"snssdk.com", @"pangolin", @"bytead", @"gdt.qq.com", @"qzs.qq.com",
            @"baidu.com/ad", @"baidu.com/mobad", @"kuaishou.com/ad", @"mintegral",
            @"mobvista", @"inmobi", @"facebook.com/ad", @"fbsbx.com/ad",
            @"applovin", @"vungle", @"sigmob", @"adcolony", @"ironsource",
            @"unityads", @"adtiming", @"/ad/", @"/ads/", @"adserv", @"adtrack",
            @"adclick", @"adimp", @"adx."
        ];
        NSString *path = [[NSBundle mainBundle] pathForResource:@"AdBlockConfig" ofType:@"json"];
        NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
        NSDictionary *cfg = nil;
        if (data) cfg = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![cfg isKindOfClass:[NSDictionary class]]) cfg = @{};

        kAdLog       = [cfg[@"log"] boolValue];
        kBlockView   = cfg[@"block_view"] ? [cfg[@"block_view"] boolValue] : YES;
        kBlockRequest= cfg[@"block_request"] ? [cfg[@"block_request"] boolValue] : YES;
        kBlockSplash = cfg[@"block_splash"] ? [cfg[@"block_splash"] boolValue] : YES;
        kBlockReward = cfg[@"block_reward"] ? [cfg[@"block_reward"] boolValue] : YES;
        kBlockWeb    = cfg[@"block_web"] ? [cfg[@"block_web"] boolValue] : YES;
        NSArray *ec = ABArray(cfg[@"class_keywords"], @[]);
        NSArray *eu = ABArray(cfg[@"url_keywords"], @[]);
        kClassKeywords = [defClass arrayByAddingObjectsFromArray:ec];
        kUrlKeywords   = [defUrl arrayByAddingObjectsFromArray:eu];
        ADLOG(@"配置已加载 view=%d request=%d splash=%d reward=%d web=%d",
              kBlockView, kBlockRequest, kBlockSplash, kBlockReward, kBlockWeb);
    }
}

/* ==========================================================================
 * 1) 主流广告 SDK 精准拦截（每个方法一个 static C 函数作为新 IMP）
 * ========================================================================== */

/* ---- AdMob ---- */
static IMP orig_GADBannerView_loadRequest = NULL;
static void hook_GADBannerView_loadRequest(id self, SEL _cmd, id request) {
    (void)self; (void)_cmd; (void)request;
    ADLOG(@"拦截 AdMob 横幅");
}

static IMP orig_GADBannerView_setHidden = NULL;
static void hook_GADBannerView_setHidden(id self, SEL _cmd, BOOL hidden) {
    (void)hidden;
    if (orig_GADBannerView_setHidden)
        ((void (*)(id, SEL, BOOL))orig_GADBannerView_setHidden)(self, _cmd, YES);
}

static IMP orig_GADInterstitial_loadRequest = NULL;
static void hook_GADInterstitial_loadRequest(id self, SEL _cmd, id request) {
    (void)self; (void)_cmd; (void)request;
    ADLOG(@"拦截 AdMob 插屏");
}

static IMP orig_GADInterstitialAd_load = NULL;
static void hook_GADInterstitialAd_load(id self, SEL _cmd, id request, id handler) {
    (void)self; (void)_cmd; (void)request; (void)handler;
    ADLOG(@"拦截 AdMob 插屏加载");
}

static IMP orig_GADRewardedAd_load = NULL;
static void hook_GADRewardedAd_load(id self, SEL _cmd, id request, id handler) {
    if (kBlockReward) { ADLOG(@"拦截 AdMob 激励视频"); return; }
    if (orig_GADRewardedAd_load)
        ((void (*)(id, SEL, id, id))orig_GADRewardedAd_load)(self, _cmd, request, handler);
}

static IMP orig_GADNativeAdLoader_load = NULL;
static void hook_GADNativeAdLoader_load(id self, SEL _cmd, id request) {
    if (kBlockView) { ADLOG(@"拦截 AdMob 原生广告"); return; }
    if (orig_GADNativeAdLoader_load)
        ((void (*)(id, SEL, id))orig_GADNativeAdLoader_load)(self, _cmd, request);
}

/* ---- 穿山甲 ---- */
static IMP orig_BUNativeExpressSplashView_load = NULL;
static void hook_BUNativeExpressSplashView_load(id self, SEL _cmd) {
    if (kBlockSplash) { ADLOG(@"拦截穿山甲开屏"); return; }
    if (orig_BUNativeExpressSplashView_load)
        ((void (*)(id, SEL))orig_BUNativeExpressSplashView_load)(self, _cmd);
}

static IMP orig_BUBannerAdView_load = NULL;
static void hook_BUBannerAdView_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截穿山甲横幅");
}

static IMP orig_BUNativeExpressBannerView_load = NULL;
static void hook_BUNativeExpressBannerView_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截穿山甲原生横幅");
}

static IMP orig_BUNativeExpressAdView_load = NULL;
static void hook_BUNativeExpressAdView_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截穿山甲原生广告");
}

static IMP orig_BUNativeExpressRewardedVideoAd_load = NULL;
static void hook_BUNativeExpressRewardedVideoAd_load(id self, SEL _cmd) {
    if (kBlockReward) { ADLOG(@"拦截穿山甲激励视频"); return; }
    if (orig_BUNativeExpressRewardedVideoAd_load)
        ((void (*)(id, SEL))orig_BUNativeExpressRewardedVideoAd_load)(self, _cmd);
}

static IMP orig_BUFullscreenVideoAd_load = NULL;
static void hook_BUFullscreenVideoAd_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截穿山甲全屏视频");
}

/* ---- 优量汇 ---- */
static IMP orig_GDTUnifiedBannerView_load = NULL;
static void hook_GDTUnifiedBannerView_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截优量汇横幅");
}

static IMP orig_GDTNativeExpressAd_load = NULL;
static void hook_GDTNativeExpressAd_load(id self, SEL _cmd, NSInteger n) {
    (void)self; (void)_cmd; (void)n;
    ADLOG(@"拦截优量汇原生广告");
}

static IMP orig_GDTUnifiedInterstitialAd_load = NULL;
static void hook_GDTUnifiedInterstitialAd_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截优量汇插屏");
}

static IMP orig_GDTRewardVideoAd_load = NULL;
static void hook_GDTRewardVideoAd_load(id self, SEL _cmd) {
    if (kBlockReward) { ADLOG(@"拦截优量汇激励视频"); return; }
    if (orig_GDTRewardVideoAd_load)
        ((void (*)(id, SEL))orig_GDTRewardVideoAd_load)(self, _cmd);
}

static IMP orig_GDTSplashAd_init = NULL;
static id hook_GDTSplashAd_init(id self, SEL _cmd, id appId, id pid, id delegate, id window) {
    if (kBlockSplash) { ADLOG(@"拦截优量汇开屏"); return nil; }
    if (orig_GDTSplashAd_init)
        return ((id (*)(id, SEL, id, id, id, id))orig_GDTSplashAd_init)(self, _cmd, appId, pid, delegate, window);
    return nil;
}

/* ---- 百度 ---- */
static IMP orig_BaiduMobAdView_start = NULL;
static void hook_BaiduMobAdView_start(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截百度横幅");
}

static IMP orig_BaiduMobAdInterstitial_load = NULL;
static void hook_BaiduMobAdInterstitial_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截百度插屏");
}

static IMP orig_BaiduMobAdSplash_load = NULL;
static void hook_BaiduMobAdSplash_load(id self, SEL _cmd, id window) {
    if (kBlockSplash) { ADLOG(@"拦截百度开屏"); return; }
    if (orig_BaiduMobAdSplash_load)
        ((void (*)(id, SEL, id))orig_BaiduMobAdSplash_load)(self, _cmd, window);
}

/* ---- Mintegral ---- */
static IMP orig_MTGBannerAdView_load = NULL;
static void hook_MTGBannerAdView_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Mintegral 横幅");
}

static IMP orig_MTGInterstitialAd_load = NULL;
static void hook_MTGInterstitialAd_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Mintegral 插屏");
}

static IMP orig_MTGRewardAd_load = NULL;
static void hook_MTGRewardAd_load(id self, SEL _cmd, id pid) {
    if (kBlockReward) { ADLOG(@"拦截 Mintegral 激励"); return; }
    if (orig_MTGRewardAd_load)
        ((void (*)(id, SEL, id))orig_MTGRewardAd_load)(self, _cmd, pid);
}

static IMP orig_MTGSplashAd_load = NULL;
static void hook_MTGSplashAd_load(id self, SEL _cmd) {
    if (kBlockSplash) { ADLOG(@"拦截 Mintegral 开屏"); return; }
    if (orig_MTGSplashAd_load)
        ((void (*)(id, SEL))orig_MTGSplashAd_load)(self, _cmd);
}

/* ---- Inmobi ---- */
static IMP orig_IMBanner_load = NULL;
static void hook_IMBanner_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Inmobi 横幅");
}

static IMP orig_IMInterstitial_load = NULL;
static void hook_IMInterstitial_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Inmobi 插屏");
}

static IMP orig_IMNative_load = NULL;
static void hook_IMNative_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Inmobi 原生");
}

static IMP orig_IMRewardedAd_load = NULL;
static void hook_IMRewardedAd_load(id self, SEL _cmd) {
    if (kBlockReward) { ADLOG(@"拦截 Inmobi 激励"); return; }
    if (orig_IMRewardedAd_load)
        ((void (*)(id, SEL))orig_IMRewardedAd_load)(self, _cmd);
}

/* ---- Facebook ---- */
static IMP orig_FBAdView_load = NULL;
static void hook_FBAdView_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Facebook 横幅");
}

static IMP orig_FBInterstitialAd_load = NULL;
static void hook_FBInterstitialAd_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Facebook 插屏");
}

static IMP orig_FBRewardedVideoAd_load = NULL;
static void hook_FBRewardedVideoAd_load(id self, SEL _cmd) {
    if (kBlockReward) { ADLOG(@"拦截 Facebook 激励"); return; }
    if (orig_FBRewardedVideoAd_load)
        ((void (*)(id, SEL))orig_FBRewardedVideoAd_load)(self, _cmd);
}

static IMP orig_FBNativeAd_load = NULL;
static void hook_FBNativeAd_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Facebook 原生");
}

/* ---- AppLovin ---- */
static IMP orig_ALAdView_loadNext = NULL;
static void hook_ALAdView_loadNext(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 AppLovin 横幅");
}

static IMP orig_ALInterstitialAd_load = NULL;
static void hook_ALInterstitialAd_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 AppLovin 插屏");
}

static IMP orig_ALRewardedAd_load = NULL;
static void hook_ALRewardedAd_load(id self, SEL _cmd) {
    if (kBlockReward) { ADLOG(@"拦截 AppLovin 激励"); return; }
    if (orig_ALRewardedAd_load)
        ((void (*)(id, SEL))orig_ALRewardedAd_load)(self, _cmd);
}

/* ---- Vungle / Sigmob / 快手 / 360 ---- */
static IMP orig_VungleAd_load = NULL;
static void hook_VungleAd_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Vungle 广告");
}

static IMP orig_WindBannerAd_load = NULL;
static void hook_WindBannerAd_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Sigmob 横幅");
}

static IMP orig_WindInterstitialAd_load = NULL;
static void hook_WindInterstitialAd_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 Sigmob 插屏");
}

static IMP orig_KSAdBannerView_load = NULL;
static void hook_KSAdBannerView_load(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截快手横幅");
}

static IMP orig_KSAdSplashAd_load = NULL;
static void hook_KSAdSplashAd_load(id self, SEL _cmd) {
    if (kBlockSplash) { ADLOG(@"拦截快手开屏"); return; }
    if (orig_KSAdSplashAd_load)
        ((void (*)(id, SEL))orig_KSAdSplashAd_load)(self, _cmd);
}

static IMP orig_QADView_start = NULL;
static void hook_QADView_start(id self, SEL _cmd) {
    (void)self; (void)_cmd;
    ADLOG(@"拦截 360 广告");
}

/* ==========================================================================
 * 2) 通用视图拦截：任何广告 view 都不加入界面（覆盖私有 / 未知 SDK）
 * ========================================================================== */
static IMP orig_UIView_addSubview = NULL;
static void hook_UIView_addSubview(id self, SEL _cmd, id view) {
    if (ABShouldHideAdView(view)) return;
    if (orig_UIView_addSubview)
        ((void (*)(id, SEL, id))orig_UIView_addSubview)(self, _cmd, view);
}

static IMP orig_UIView_insertAtIndex = NULL;
static void hook_UIView_insertAtIndex(id self, SEL _cmd, id view, NSInteger idx) {
    if (ABShouldHideAdView(view)) return;
    if (orig_UIView_insertAtIndex)
        ((void (*)(id, SEL, id, NSInteger))orig_UIView_insertAtIndex)(self, _cmd, view, idx);
}

static IMP orig_UIView_insertAbove = NULL;
static void hook_UIView_insertAbove(id self, SEL _cmd, id view, id sibling) {
    if (ABShouldHideAdView(view)) return;
    if (orig_UIView_insertAbove)
        ((void (*)(id, SEL, id, id))orig_UIView_insertAbove)(self, _cmd, view, sibling);
}

static IMP orig_UIView_insertBelow = NULL;
static void hook_UIView_insertBelow(id self, SEL _cmd, id view, id sibling) {
    if (ABShouldHideAdView(view)) return;
    if (orig_UIView_insertBelow)
        ((void (*)(id, SEL, id, id))orig_UIView_insertBelow)(self, _cmd, view, sibling);
}

static IMP orig_UIView_bringFront = NULL;
static void hook_UIView_bringFront(id self, SEL _cmd, id view) {
    if (ABShouldHideAdView(view)) {
        if ([view respondsToSelector:@selector(setHidden:)]) [(UIView *)view setHidden:YES];
        return;
    }
    if (orig_UIView_bringFront)
        ((void (*)(id, SEL, id))orig_UIView_bringFront)(self, _cmd, view);
}

/* ==========================================================================
 * 3) 网络层拦截：广告请求直接不发出（直接 hook ObjC 方法，无需 fishhook）
 * ========================================================================== */
static IMP orig_NSURLSession_dataTaskRequest = NULL;
static id hook_NSURLSession_dataTaskRequest(id self, SEL _cmd, id request) {
    if (ABIsAdURL(request)) {
        ADLOG(@"拦截广告请求 %@", [(NSURLRequest *)request URL].absoluteString);
        if (orig_NSURLSession_dataTaskRequest)
            return ((id (*)(id, SEL, id))orig_NSURLSession_dataTaskRequest)(self, _cmd, ABBlankRequest());
        return nil;
    }
    if (orig_NSURLSession_dataTaskRequest)
        return ((id (*)(id, SEL, id))orig_NSURLSession_dataTaskRequest)(self, _cmd, request);
    return nil;
}

static IMP orig_NSURLSession_dataTaskURL = NULL;
static id hook_NSURLSession_dataTaskURL(id self, SEL _cmd, id url) {
    if (ABIsAdURL(url)) {
        ADLOG(@"拦截广告请求 %@", [(NSURL *)url absoluteString]);
        if (orig_NSURLSession_dataTaskURL)
            return ((id (*)(id, SEL, id))orig_NSURLSession_dataTaskURL)(self, _cmd, [NSURL URLWithString:kAdBlankURL]);
        return nil;
    }
    if (orig_NSURLSession_dataTaskURL)
        return ((id (*)(id, SEL, id))orig_NSURLSession_dataTaskURL)(self, _cmd, url);
    return nil;
}

static IMP orig_NSURLSession_dataTaskRequestHandler = NULL;
static id hook_NSURLSession_dataTaskRequestHandler(id self, SEL _cmd, id request, id handler) {
    if (ABIsAdURL(request)) {
        ADLOG(@"拦截广告请求 %@", [(NSURLRequest *)request URL].absoluteString);
        if (orig_NSURLSession_dataTaskRequestHandler)
            return ((id (*)(id, SEL, id, id))orig_NSURLSession_dataTaskRequestHandler)(self, _cmd, ABBlankRequest(), handler);
        return nil;
    }
    if (orig_NSURLSession_dataTaskRequestHandler)
        return ((id (*)(id, SEL, id, id))orig_NSURLSession_dataTaskRequestHandler)(self, _cmd, request, handler);
    return nil;
}

static IMP orig_NSURLSession_dataTaskURLHandler = NULL;
static id hook_NSURLSession_dataTaskURLHandler(id self, SEL _cmd, id url, id handler) {
    if (ABIsAdURL(url)) {
        ADLOG(@"拦截广告请求 %@", [(NSURL *)url absoluteString]);
        if (orig_NSURLSession_dataTaskURLHandler)
            return ((id (*)(id, SEL, id, id))orig_NSURLSession_dataTaskURLHandler)(self, _cmd, [NSURL URLWithString:kAdBlankURL], handler);
        return nil;
    }
    if (orig_NSURLSession_dataTaskURLHandler)
        return ((id (*)(id, SEL, id, id))orig_NSURLSession_dataTaskURLHandler)(self, _cmd, url, handler);
    return nil;
}

static IMP orig_NSURLConnection_sendAsync = NULL;
static void hook_NSURLConnection_sendAsync(id self, SEL _cmd, id request, id queue, id handler) {
    if (ABIsAdURL(request)) { ADLOG(@"拦截 NSURLConnection 广告请求"); return; }
    if (orig_NSURLConnection_sendAsync)
        ((void (*)(id, SEL, id, id, id))orig_NSURLConnection_sendAsync)(self, _cmd, request, queue, handler);
}

static IMP orig_NSURLConnection_sendSync = NULL;
static NSData *hook_NSURLConnection_sendSync(id self, SEL _cmd, id request, id *response, NSError **error) {
    if (ABIsAdURL(request)) { ADLOG(@"拦截同步广告请求"); return [NSData data]; }
    if (orig_NSURLConnection_sendSync)
        return ((NSData *(*)(id, SEL, id, id *, NSError **))orig_NSURLConnection_sendSync)(self, _cmd, request, response, error);
    return [NSData data];
}

/* ==========================================================================
 * 4) WebView 拦截：页面里的广告 iframe / 脚本
 * ========================================================================== */
static IMP orig_WKWebView_loadRequest = NULL;
static void hook_WKWebView_loadRequest(id self, SEL _cmd, id request) {
    if (kBlockWeb && ABIsAdURL(request)) {
        ADLOG(@"拦截 WKWebView 广告 %@", [(NSURLRequest *)request URL].absoluteString);
        return;
    }
    if (orig_WKWebView_loadRequest)
        ((void (*)(id, SEL, id))orig_WKWebView_loadRequest)(self, _cmd, request);
}

static IMP orig_UIWebView_loadRequest = NULL;
static void hook_UIWebView_loadRequest(id self, SEL _cmd, id request) {
    if (kBlockWeb && ABIsAdURL(request)) {
        ADLOG(@"拦截 UIWebView 广告 %@", [(NSURLRequest *)request URL].absoluteString);
        return;
    }
    if (orig_UIWebView_loadRequest)
        ((void (*)(id, SEL, id))orig_UIWebView_loadRequest)(self, _cmd, request);
}

/* ==========================================================================
 * 5) 集中注册：注册前用 objc_getClass 判断类是否存在，不存在则跳过；
 *    延迟重试可覆盖运行时才动态出现的广告 SDK 类。
 * ========================================================================== */
#define HOOK_INST(className, sel, fn) do { \
    Class cls = objc_getClass(className); \
    if (cls != Nil) HKInstance(cls, @selector(sel), (IMP)hook_##fn, &orig_##fn); \
} while (0)

#define HOOK_CLASS(className, sel, fn) do { \
    Class cls = objc_getClass(className); \
    if (cls != Nil) HKClass(cls, @selector(sel), (IMP)hook_##fn, &orig_##fn); \
} while (0)

static void ABRegisterHooks(void) {
    /* AdMob */
    HOOK_INST("GADBannerView", loadRequest:, GADBannerView_loadRequest);
    HOOK_INST("GADBannerView", setHidden:, GADBannerView_setHidden);
    HOOK_INST("GADInterstitial", loadRequest:, GADInterstitial_loadRequest);
    HOOK_CLASS("GADInterstitialAd", loadAdWithRequest:completionHandler:, GADInterstitialAd_load);
    HOOK_CLASS("GADRewardedAd", loadAdWithRequest:completionHandler:, GADRewardedAd_load);
    HOOK_INST("GADNativeAdLoader", loadAdWithRequest:, GADNativeAdLoader_load);

    /* 穿山甲 */
    HOOK_INST("BUNativeExpressSplashView", loadAdData, BUNativeExpressSplashView_load);
    HOOK_INST("BUBannerAdView", loadAdData, BUBannerAdView_load);
    HOOK_INST("BUNativeExpressBannerView", loadAdData, BUNativeExpressBannerView_load);
    HOOK_INST("BUNativeExpressAdView", loadAdData, BUNativeExpressAdView_load);
    HOOK_INST("BUNativeExpressRewardedVideoAd", loadAdData, BUNativeExpressRewardedVideoAd_load);
    HOOK_INST("BUFullscreenVideoAd", loadAdData, BUFullscreenVideoAd_load);

    /* 优量汇 */
    HOOK_INST("GDTUnifiedBannerView", loadAd, GDTUnifiedBannerView_load);
    HOOK_INST("GDTNativeExpressAd", loadAd:, GDTNativeExpressAd_load);
    HOOK_INST("GDTUnifiedInterstitialAd", loadAd, GDTUnifiedInterstitialAd_load);
    HOOK_INST("GDTRewardVideoAd", loadAd, GDTRewardVideoAd_load);
    HOOK_INST("GDTSplashAd", initWithAppId:placementId:delegate:window:, GDTSplashAd_init);

    /* 百度 */
    HOOK_INST("BaiduMobAdView", start, BaiduMobAdView_start);
    HOOK_INST("BaiduMobAdInterstitial", load, BaiduMobAdInterstitial_load);
    HOOK_INST("BaiduMobAdSplash", loadAndDisplayUsingKeyWindow:, BaiduMobAdSplash_load);

    /* Mintegral */
    HOOK_INST("MTGBannerAdView", loadAd, MTGBannerAdView_load);
    HOOK_INST("MTGInterstitialAd", loadAd, MTGInterstitialAd_load);
    HOOK_INST("MTGRewardAd", loadAdWithPlacementId:, MTGRewardAd_load);
    HOOK_INST("MTGSplashAd", loadAd, MTGSplashAd_load);

    /* Inmobi */
    HOOK_INST("IMBanner", load, IMBanner_load);
    HOOK_INST("IMInterstitial", loadAd, IMInterstitial_load);
    HOOK_INST("IMNative", loadAd, IMNative_load);
    HOOK_INST("IMRewardedAd", loadAd, IMRewardedAd_load);

    /* Facebook */
    HOOK_INST("FBAdView", loadAd, FBAdView_load);
    HOOK_INST("FBInterstitialAd", loadAd, FBInterstitialAd_load);
    HOOK_INST("FBRewardedVideoAd", loadAd, FBRewardedVideoAd_load);
    HOOK_INST("FBNativeAd", loadAd, FBNativeAd_load);

    /* AppLovin */
    HOOK_INST("ALAdView", loadNextAd, ALAdView_loadNext);
    HOOK_INST("ALInterstitialAd", loadAd, ALInterstitialAd_load);
    HOOK_INST("ALRewardedAd", loadAd, ALRewardedAd_load);

    /* Vungle / Sigmob / 快手 / 360 */
    HOOK_INST("VungleAd", loadAd, VungleAd_load);
    HOOK_INST("WindBannerAd", loadAd, WindBannerAd_load);
    HOOK_INST("WindInterstitialAd", loadAd, WindInterstitialAd_load);
    HOOK_INST("KSAdBannerView", loadAdData, KSAdBannerView_load);
    HOOK_INST("KSAdSplashAd", loadAdData, KSAdSplashAd_load);
    HOOK_INST("QADView", start, QADView_start);

    /* 通用视图 */
    HOOK_INST("UIView", addSubview:, UIView_addSubview);
    HOOK_INST("UIView", insertSubview:atIndex:, UIView_insertAtIndex);
    HOOK_INST("UIView", insertSubview:aboveSubview:, UIView_insertAbove);
    HOOK_INST("UIView", insertSubview:belowSubview:, UIView_insertBelow);
    HOOK_INST("UIView", bringSubviewToFront:, UIView_bringFront);

    /* 网络层 */
    HOOK_INST("NSURLSession", dataTaskWithRequest:, NSURLSession_dataTaskRequest);
    HOOK_INST("NSURLSession", dataTaskWithURL:, NSURLSession_dataTaskURL);
    HOOK_INST("NSURLSession", dataTaskWithRequest:completionHandler:, NSURLSession_dataTaskRequestHandler);
    HOOK_INST("NSURLSession", dataTaskWithURL:completionHandler:, NSURLSession_dataTaskURLHandler);
    HOOK_CLASS("NSURLConnection", sendAsynchronousRequest:queue:completionHandler:, NSURLConnection_sendAsync);
    HOOK_CLASS("NSURLConnection", sendSynchronousRequest:returningResponse:error:, NSURLConnection_sendSync);

    /* WebView */
    HOOK_INST("WKWebView", loadRequest:, WKWebView_loadRequest);
    HOOK_INST("UIWebView", loadRequest:, UIWebView_loadRequest);
}

__attribute__((constructor)) static void ADInit(void) {
    ABLoadConfig();
    ABRegisterHooks(); /* 首次注册：类不存在则跳过，不依赖越狱库 */

    /* 延迟重试：广告 SDK 若在启动后才动态注册类，仍可被覆盖。
       使用系统 GCD，无外部依赖；ABHookMethod 内部会跳过已 hook 的方法。 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool { ABRegisterHooks(); }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool { ABRegisterHooks(); }
    });
}
