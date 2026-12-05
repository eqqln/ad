/* ============================================================================
 * BrandKit — 品牌信息替换插件（无 Substrate / 无越狱依赖版）
 * ----------------------------------------------------------------------------
 * 作用：运行时把 App 内的「原域名 / 原品牌名」替换成你自己的，
 *       并改写 App 读到的显示名称，无需改二进制字节。
 * 配置：App 根目录 BrandKitConfig.json（网站按每个 App 单独写入）
 *   {
 *     "old_domain": "旧域名（由网站扫描 IPA 自动识别）",
 *     "new_domain": "你的域名",
 *     "old_brand":  "旧品牌名",
 *     "new_brand":  "你的品牌名",
 *     "display_name": "显示的名称（可空）",
 *     "enable": true
 *   }
 * 编译：Xcode iOS SDK + clang（见 Makefile）
 * ========================================================================== */

#import <UIKit/UIKit.h>
#import "../Hooking.h"

// ---------- 默认值（网站写入的配置会覆盖） ----------
#define OLD_DOMAIN      @""
#define NEW_DOMAIN      @""
#define OLD_BRAND       @""
#define NEW_BRAND       @""
#define DISPLAY_NAME    @""
#define KW_REWRITE      YES
// ------------------------------------------------

static NSString *gOldDomain = OLD_DOMAIN;
static NSString *gNewDomain = NEW_DOMAIN;
static NSString *gOldBrand = OLD_BRAND;
static NSString *gNewBrand = NEW_BRAND;
static NSString *gDisplayName = DISPLAY_NAME;
static BOOL gRewrite = KW_REWRITE;

static NSString *safeStr(id v, NSString *def) {
    return ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) ? (NSString *)v : def;
}

/* 统一改写：先换域名，再换品牌名 */
static NSString *rewriteURL(NSString *s) {
    if (!s || !gRewrite) return s;
    NSString *r = s;
    if (gOldDomain.length && gNewDomain.length &&
        [r rangeOfString:gOldDomain options:NSCaseInsensitiveSearch].location != NSNotFound) {
        r = [r stringByReplacingOccurrencesOfString:gOldDomain
                                         withString:gNewDomain
                                            options:NSCaseInsensitiveSearch
                                              range:NSMakeRange(0, r.length)];
    }
    if (gOldBrand.length && gNewBrand.length &&
        [r rangeOfString:gOldBrand options:NSCaseInsensitiveSearch].location != NSNotFound) {
        r = [r stringByReplacingOccurrencesOfString:gOldBrand
                                         withString:gNewBrand
                                            options:NSCaseInsensitiveSearch
                                              range:NSMakeRange(0, r.length)];
    }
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
        if (r && ![r isEqualToString:s]) {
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

#pragma mark - Hook 5/6: 显示名称改写

static IMP gOrigNSBundleInfoDictionary = NULL;

static NSDictionary *HKNSBundleInfoDictionary(id self, SEL _cmd) {
    NSDictionary *origin = nil;
    if (gOrigNSBundleInfoDictionary) {
        origin = ((NSDictionary *(*)(id, SEL))gOrigNSBundleInfoDictionary)(self, _cmd);
    }
    if (![origin isKindOfClass:[NSDictionary class]]) return origin;

    NSString *name = gDisplayName.length ? gDisplayName : gNewBrand;
    if (!name.length) return origin;

    NSMutableDictionary *d = [origin mutableCopy];
    if (d[@"CFBundleDisplayName"] || gDisplayName.length) d[@"CFBundleDisplayName"] = name;
    if (d[@"CFBundleName"] || gDisplayName.length) d[@"CFBundleName"] = name;
    return d;
}

static IMP gOrigNSBundleObjectForKey = NULL;

static id HKNSBundleObjectForKey(id self, SEL _cmd, NSString *key) {
    id v = nil;
    if (gOrigNSBundleObjectForKey) {
        v = ((id (*)(id, SEL, NSString *))gOrigNSBundleObjectForKey)(self, _cmd, key);
    }
    if (![key isKindOfClass:[NSString class]]) return v;
    NSString *name = gDisplayName.length ? gDisplayName : gNewBrand;
    if (!name.length) return v;
    if ([key isEqualToString:@"CFBundleDisplayName"] || [key isEqualToString:@"CFBundleName"]) {
        return name;
    }
    return v;
}

#pragma mark - 初始化（constructor 中读配置 + 注册 hook）

__attribute__((constructor)) static void BrandKitInit(void) {
    @autoreleasepool {
        NSString *path = ABFindConfigJSON(@"BrandKitConfig");
        if (path) {
            NSData *data = [NSData dataWithContentsOfFile:path];
            NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if ([cfg isKindOfClass:[NSDictionary class]]) {
                /* 兼容两套键名：old/new 与 domain/brand_name */
                gOldDomain   = safeStr(cfg[@"old_domain"], gOldDomain);
                gNewDomain   = safeStr(cfg[@"new_domain"], safeStr(cfg[@"domain"], gNewDomain));
                gOldBrand    = safeStr(cfg[@"old_brand"], gOldBrand);
                gNewBrand    = safeStr(cfg[@"new_brand"], safeStr(cfg[@"brand_name"], gNewBrand));
                gDisplayName = safeStr(cfg[@"display_name"], gDisplayName);
                if (cfg[@"enable"] != nil) gRewrite = [cfg[@"enable"] boolValue];
                NSLog(@"[BrandKit] 配置已加载 old=%@ new=%@ brand=%@->%@ name=%@",
                      gOldDomain, gNewDomain, gOldBrand, gNewBrand, gDisplayName);
            }
        }

        // 类不存在时 HK 系列函数会安全跳过
        HKRegisterClass("NSURL", "URLWithString:", (IMP)HKNSURLURLWithString, NULL, &gOrigNSURLURLWithString);
        HKRegisterInstance("NSURL", "initWithString:", (IMP)HKNSURLInitWithString, NULL, &gOrigNSURLInitWithString);
        HKRegisterClass("NSURLRequest", "requestWithURL:", (IMP)HKNSURLRequestRequestWithURL, NULL, &gOrigNSURLRequestWithURL);
        HKRegisterInstance("NSUserDefaults", "stringForKey:", (IMP)HKNSUserDefaultsStringForKey, NULL, &gOrigNSUserDefaultsStringForKey);
        HKRegisterInstance("NSBundle", "infoDictionary", (IMP)HKNSBundleInfoDictionary, NULL, &gOrigNSBundleInfoDictionary);
        HKRegisterInstance("NSBundle", "objectForInfoDictionaryKey:", (IMP)HKNSBundleObjectForKey, NULL, &gOrigNSBundleObjectForKey);
    }
}
