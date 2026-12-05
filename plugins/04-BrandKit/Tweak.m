/* ============================================================================
 * BrandKit — 品牌建设 / 域名改写插件（无 Substrate / 无越狱依赖版）
 * 功能：运行时统一改写 App 内的域名、品牌名、显示名，无需改二进制字节。
 * 配置：从 IPA 内 BrandKitConfig.json 读取（由授权中心按每个 App 写入）
 * 编译：Xcode iOS SDK + clang（见 Makefile）
 * ========================================================================== */

#import <UIKit/UIKit.h>
#import "../Hooking.h"

// ---------- 默认值（网站写入的配置会覆盖） ----------
#define OLD_DOMAIN      @"source-domain.com"
#define NEW_DOMAIN      @"yourdomain.com"
#define OLD_BRAND       @"SourceBrand"
#define NEW_BRAND       @"YourBrand"
#define KW_REWRITE      YES
// ------------------------------------------------

static NSString *gOldDomain = OLD_DOMAIN;
static NSString *gNewDomain = NEW_DOMAIN;
static NSString *gOldBrand = OLD_BRAND;
static NSString *gNewBrand = NEW_BRAND;
static NSString *gDisplayName = @"";
static BOOL gRewrite = KW_REWRITE;

static NSString *safeStr(id v, NSString *def) {
    return ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) ? (NSString *)v : def;
}

static NSString *rewriteURL(NSString *s) {
    if (!s || !gRewrite) return s;
    NSString *r = [s stringByReplacingOccurrencesOfString:gOldDomain withString:gNewDomain options:NSCaseInsensitiveSearch range:NSMakeRange(0, s.length)];
    if ([gOldBrand length]) r = [r stringByReplacingOccurrencesOfString:gOldBrand withString:gNewBrand];
    return r;
}

#pragma mark - Hook 1: +[NSURL URLWithString:]

static IMP gOrigNSURLURLWithString = NULL;

static id HKNSURLURLWithString(id self, SEL _cmd, NSString *URLString) {
    if (gOrigNSURLURLWithString) {
        return ((id (*)(id, SEL, NSString *))gOrigNSURLURLWithString)(self, _cmd, rewriteURL(URLString));
    }
    return nil;
}

#pragma mark - Hook 2: -[NSURL initWithString:]

static IMP gOrigNSURLInitWithString = NULL;

static id HKNSURLInitWithString(id self, SEL _cmd, NSString *URLString) {
    if (gOrigNSURLInitWithString) {
        return ((id (*)(id, SEL, NSString *))gOrigNSURLInitWithString)(self, _cmd, rewriteURL(URLString));
    }
    return nil;
}

#pragma mark - Hook 3: +[NSURLRequest requestWithURL:]

static IMP gOrigNSURLRequestWithURL = NULL;

static id HKNSURLRequestRequestWithURL(id self, SEL _cmd, NSURL *url) {
    if (gOrigNSURLRequestWithURL) {
        NSString *s = url.absoluteString;
        NSString *r = rewriteURL(s);
        if (![r isEqualToString:s]) {
            return ((id (*)(id, SEL, NSURL *))gOrigNSURLRequestWithURL)(self, _cmd, [NSURL URLWithString:r]);
        }
        return ((id (*)(id, SEL, NSURL *))gOrigNSURLRequestWithURL)(self, _cmd, url);
    }
    return nil;
}

#pragma mark - Hook 4: -[NSUserDefaults stringForKey:]

static IMP gOrigNSUserDefaultsStringForKey = NULL;

static NSString *HKNSUserDefaultsStringForKey(id self, SEL _cmd, NSString *key) {
    NSString *v = nil;
    if (gOrigNSUserDefaultsStringForKey) {
        v = ((NSString *(*)(id, SEL, NSString *))gOrigNSUserDefaultsStringForKey)(self, _cmd, key);
    }
    if ([v isKindOfClass:[NSString class]]) return rewriteURL(v);
    return v;
}

#pragma mark - Hook 5: -[NSBundle infoDictionary]

static IMP gOrigNSBundleInfoDictionary = NULL;

static NSDictionary *HKNSBundleInfoDictionary(id self, SEL _cmd) {
    NSDictionary *origin = nil;
    if (gOrigNSBundleInfoDictionary) {
        origin = ((NSDictionary *(*)(id, SEL))gOrigNSBundleInfoDictionary)(self, _cmd);
    }
    NSMutableDictionary *d = [origin mutableCopy] ?: [NSMutableDictionary dictionary];
    if ([gDisplayName length]) {
        d[@"CFBundleDisplayName"] = gDisplayName;
        d[@"CFBundleName"] = gDisplayName;
    } else if (d[@"CFBundleDisplayName"]) {
        d[@"CFBundleDisplayName"] = gNewBrand;
    }
    return d;
}

#pragma mark - 初始化（constructor 中读配置 + 注册 hook）

__attribute__((constructor)) static void BrandKitInit(void) {
    @autoreleasepool {
        NSString *path = [[NSBundle mainBundle] pathForResource:@"BrandKitConfig" ofType:@"json"];
        if (path) {
            NSData *data = [NSData dataWithContentsOfFile:path];
            NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if ([cfg isKindOfClass:[NSDictionary class]]) {
                if (cfg[@"domain"]) gNewDomain = safeStr(cfg[@"domain"], gNewDomain);
                if (cfg[@"brand_name"]) gNewBrand = safeStr(cfg[@"brand_name"], gNewBrand);
                if (cfg[@"display_name"]) gDisplayName = safeStr(cfg[@"display_name"], gDisplayName);
                if (cfg[@"enable"]) gRewrite = [cfg[@"enable"] boolValue];
            }
        }

        // 类不存在时 HK 系列函数会安全跳过
        HKRegisterClass("NSURL", "URLWithString:", (IMP)HKNSURLURLWithString, NULL, &gOrigNSURLURLWithString);
        HKRegisterInstance("NSURL", "initWithString:", (IMP)HKNSURLInitWithString, NULL, &gOrigNSURLInitWithString);
        HKRegisterClass("NSURLRequest", "requestWithURL:", (IMP)HKNSURLRequestRequestWithURL, NULL, &gOrigNSURLRequestWithURL);
        HKRegisterInstance("NSUserDefaults", "stringForKey:", (IMP)HKNSUserDefaultsStringForKey, NULL, &gOrigNSUserDefaultsStringForKey);
        HKRegisterInstance("NSBundle", "infoDictionary", (IMP)HKNSBundleInfoDictionary, NULL, &gOrigNSBundleInfoDictionary);
    }
}
