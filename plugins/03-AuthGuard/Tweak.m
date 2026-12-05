/* ============================================================================
 * AuthGuard — 授权激活插件（无 Substrate / 无越狱依赖版）
 * ----------------------------------------------------------------------------
 * 业务流程：
 *   免费用户用网站加插件导出 IPA → 插件自动注入 → 打开 App 弹「软件激活」
 *   → 输入站长下发的激活码 → 服务端校验状态/到期/设备数
 *   → 通过：显示「🎉 激活成功」（打码卡号 / 到期时间 / 剩余天数 / 绑定设备）
 *   → 失败：显示原因（不存在 / 已冻结 / 已过期 / 设备数已满），可重新输入
 * 配置：App 根目录 AuthGuardConfig.json（网站注入时写入）
 *   {
 *     "api_base":   "https://ipa.shengka.net",
 *     "app_key":    "AK_xxx",
 *     "app_secret": "xxx",
 *     "license":    "（可空，预置卡密则跳过输入）",
 *     "require_auth": true
 *   }
 * 编译：Xcode iOS SDK + clang（见 Makefile）
 * ========================================================================== */

#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <CommonCrypto/CommonHMAC.h>
#import <sys/sysctl.h>
#import <mach/mach.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <CFNetwork/CFNetwork.h>
#import "../Hooking.h"

// ---------- 默认值（网站写入的配置会覆盖） ----------
#define DEFAULT_API_BASE     @"https://ipa.shengka.net"
#define DEFAULT_AUTH_CODE    @""
#define BIND_DEVICE          YES
#define BLOCK_PROXY          YES
#define BLOCK_JAILBREAK      YES

#define ACT_TITLE_DEFAULT    @"软件激活"
#define ACT_MSG_DEFAULT      @"请输入激活码"
#define ACT_BTN_DEFAULT      @"激活"
#define ACT_PH_DEFAULT       @"请输入激活码"
// ------------------------------------------------

static NSString *gApiBase = DEFAULT_API_BASE;
static NSString *gAppKey = @"";
static NSString *gAppSecret = @"";
static NSString *gAuthCode = DEFAULT_AUTH_CODE;
static BOOL gRequireAuth = YES;
static BOOL gBindDevice = BIND_DEVICE;
static BOOL gBlockProxy = BLOCK_PROXY;
static BOOL gBlockJailbreak = BLOCK_JAILBREAK;

static NSString *const kCodeKey    = @"com.authguard.code";
static NSString *const kExpireKey  = @"com.authguard.expire";
static NSString *const kLimitKey   = @"com.authguard.limit";
static NSString *const kUsedKey    = @"com.authguard.devices";
static NSString *const kDevKey     = @"com.authguard.device";

static UIView *gShield = nil;          /* 未激活时盖住全屏，阻断操作 */
static UIAlertController *gAlert = nil;
static BOOL gChecking = NO;

#pragma mark - 工具

static NSString *AGSha256(NSString *s) {
    const char *c = [s UTF8String] ?: "";
    unsigned char d[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(c, (CC_LONG)strlen(c), d);
    NSMutableString *o = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [o appendFormat:@"%02x", d[i]];
    return o;
}

static NSString *AGHmac(NSString *key, NSString *data) {
    const char *k = [key UTF8String] ?: "";
    const char *d = [data UTF8String] ?: "";
    unsigned char out[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, k, strlen(k), d, strlen(d), out);
    NSMutableString *o = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [o appendFormat:@"%02x", out[i]];
    return o;
}

static NSString *AGDeviceID(void) {
    NSUUID *u = [[UIDevice currentDevice] identifierForVendor];
    return u.UUIDString ?: @"unknown";
}

static NSString *AGURLEncode(NSString *s) {
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
        @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
    return [s stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
}

static BOOL AGIsJailbroken(void) {
    NSArray *paths = @[@"/Applications/Cydia.app", @"/Library/MobileSubstrate/MobileSubstrate.dylib",
                       @"/bin/bash", @"/usr/sbin/sshd", @"/etc/apt"];
    for (NSString *p in paths) if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return YES;
    return NO;
}

static BOOL AGIsProxy(void) {
    CFDictionaryRef dict = CFNetworkCopySystemProxySettings();
    if (!dict) return NO;
    NSDictionary *proxy = CFBridgingRelease(dict);
    if (![proxy isKindOfClass:[NSDictionary class]]) return NO;
    NSNumber *httpEnable = proxy[(__bridge NSString *)kCFNetworkProxiesHTTPEnable];
    NSString *httpHost   = proxy[(__bridge NSString *)kCFNetworkProxiesHTTPProxy];
    NSNumber *socksEnable = proxy[@"SOCKSEnable"];
    NSString *socksHost   = proxy[@"SOCKSProxy"];
    return ((httpEnable.boolValue && httpHost.length > 0) ||
            (socksEnable.boolValue && socksHost.length > 0));
}

#pragma mark - 遮罩

static UIWindow *AGKeyWindow(void) {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow) return w;
    }
    return [UIApplication sharedApplication].windows.firstObject;
}

static void AGShowShield(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gShield) return;
        UIWindow *w = AGKeyWindow();
        if (!w) return;
        gShield = [[UIView alloc] initWithFrame:w.bounds];
        gShield.backgroundColor = [UIColor colorWithWhite:0.97 alpha:1.0];
        gShield.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        gShield.userInteractionEnabled = YES;

        UILabel *tip = [[UILabel alloc] initWithFrame:CGRectZero];
        tip.text = @"请先激活后使用";
        tip.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        tip.textColor = [UIColor colorWithWhite:0.45 alpha:1];
        tip.textAlignment = NSTextAlignmentCenter;
        tip.translatesAutoresizingMaskIntoConstraints = NO;
        [gShield addSubview:tip];
        [NSLayoutConstraint activateConstraints:@[
            [tip.centerXAnchor constraintEqualToAnchor:gShield.centerXAnchor],
            [tip.centerYAnchor constraintEqualToAnchor:gShield.centerYAnchor],
        ]];
        [w addSubview:gShield];
    });
}

static void AGHideShield(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [gShield removeFromSuperview];
        gShield = nil;
    });
}

#pragma mark - 激活成功

static NSString *AGMask(NSString *code) {
    if (code.length <= 9) return code;
    return [NSString stringWithFormat:@"%@****%@",
            [code substringToIndex:5], [code substringFromIndex:code.length - 4]];
}

static void AGShowSuccess(NSString *code, NSDictionary *data) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIWindow *w = AGKeyWindow();
        UIViewController *root = w.rootViewController;
        if (!root) return;

        long long expire = [data[@"expire_at"] longLongValue];
        NSInteger limit = [data[@"device_limit"] integerValue] ?: 1;
        NSInteger used  = [data[@"device_count"] integerValue] ?: 1;

        NSString *expireText = @"永久";
        NSString *remainText = @"永久有效";
        if (expire > 0) {
            NSDate *d = [NSDate dateWithTimeIntervalSince1970:(expire / 1000.0)];
            NSDateFormatter *f = [[NSDateFormatter alloc] init];
            f.dateFormat = @"yyyy-MM-dd";
            expireText = [f stringFromDate:d];
            double days = (expire / 1000.0) - [[NSDate date] timeIntervalSince1970];
            NSInteger dd = (NSInteger)ceil(days / 86400.0);
            remainText = dd > 0 ? [NSString stringWithFormat:@"剩余 %ld 天", (long)dd] : @"已到期";
        }

        NSString *body = [NSString stringWithFormat:
            @"✅ 您已激活，感谢支持！\n\n激活码：%@\n到期时间：%@（%@）\n绑定设备：%ld/%ld",
            AGMask(code), expireText, remainText, (long)used, (long)limit];

        UIAlertController *a = [UIAlertController alertControllerWithTitle:@"🎉 激活成功"
                                                                  message:body
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault handler:nil]];
        [root presentViewController:a animated:YES completion:nil];
    });
}

#pragma mark - 激活弹窗

static void AGShowActivate(NSString *reason);

static void AGDoVerify(NSString *code, void (^done)(BOOL ok, NSDictionary *data, NSString *msg)) {
    NSString *ts = [NSString stringWithFormat:@"%lld", (long long)[[NSDate date] timeIntervalSince1970]];
    NSString *nonce = [[NSUUID UUID] UUIDString];
    NSString *udid = AGDeviceID();
    NSString *raw = [NSString stringWithFormat:@"%@|%@|%@|%@|%@", gAppKey, code, udid, ts, nonce];
    NSString *sign = AGHmac(gAppSecret, raw);

    NSString *urlStr = [NSString stringWithFormat:@"%@/api/verify", gApiBase];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 15;
    [req setValue:gAppKey forHTTPHeaderField:@"X-App-Key"];
    [req setValue:ts forHTTPHeaderField:@"X-Timestamp"];
    [req setValue:nonce forHTTPHeaderField:@"X-Nonce"];
    [req setValue:sign forHTTPHeaderField:@"X-Sign"];
    [req setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];

    NSString *body = [NSString stringWithFormat:@"card=%@&udid=%@&model=%@&version=%@&bundle_id=%@",
        AGURLEncode(code), AGURLEncode(udid),
        AGURLEncode([[UIDevice currentDevice] model] ?: @""),
        AGURLEncode([[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @""),
        AGURLEncode([[NSBundle mainBundle] bundleIdentifier] ?: @"")];
    req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];

    NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (err || !data) { done(NO, nil, @"网络连接失败，请检查网络后重试"); return; }
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![json isKindOfClass:[NSDictionary class]]) { done(NO, nil, @"服务器返回异常"); return; }
            NSInteger code2 = [json[@"code"] integerValue];
            NSDictionary *d = json[@"data"];
            if (code2 == 0 && [d[@"valid"] boolValue]) { done(YES, d, nil); return; }
            NSString *msg = json[@"msg"];
            done(NO, d, msg.length ? msg : @"激活失败，请重新输入激活码");
        }];
    [task resume];
}

static void AGPersist(NSString *code, NSDictionary *data) {
    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    [u setObject:code forKey:kCodeKey];
    [u setObject:@([data[@"expire_at"] longLongValue]) forKey:kExpireKey];
    [u setObject:@([data[@"device_limit"] integerValue]) forKey:kLimitKey];
    [u setObject:@([data[@"device_count"] integerValue]) forKey:kUsedKey];
    [u synchronize];
}

static void AGShowActivate(NSString *reason) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gChecking) return;
        if (gAlert && gAlert.presentingViewController) return;
        UIWindow *w = AGKeyWindow();
        UIViewController *root = w.rootViewController;
        if (!root) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ AGShowActivate(reason); });
            return;
        }
        AGShowShield();

        NSString *msg = reason.length ? reason : ACT_MSG_DEFAULT;
        gAlert = [UIAlertController alertControllerWithTitle:ACT_TITLE_DEFAULT
                                                     message:msg
                                              preferredStyle:UIAlertControllerStyleAlert];
        [gAlert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
            tf.placeholder = ACT_PH_DEFAULT;
            tf.autocapitalizationType = UITextAutocapitalizationTypeAllCharacters;
            tf.autocorrectionType = UITextAutocorrectionTypeNo;
            tf.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];

        __weak UIAlertController *weakAlert = gAlert;
        UIAlertAction *act = [UIAlertAction actionWithTitle:ACT_BTN_DEFAULT
            style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
                NSString *input = [[weakAlert.textFields.firstObject.text ?: @"" stringByTrimmingCharactersInSet:
                                    [NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
                if (input.length == 0) {
                    gAlert = nil;
                    AGShowActivate(@"请输入激活码");
                    return;
                }
                gAlert = nil;
                gChecking = YES;
                AGShowShield();
                AGDoVerify(input, ^(BOOL ok, NSDictionary *data, NSString *m) {
                    gChecking = NO;
                    if (ok) {
                        AGPersist(input, data);
                        AGHideShield();
                        AGShowSuccess(input, data);
                    } else {
                        AGShowActivate(m ?: @"激活码无效，请重新输入");
                    }
                });
            }];
        [gAlert addAction:act];
        [root presentViewController:gAlert animated:YES completion:nil];
    });
}

#pragma mark - 启动校验

static void AGStartupCheck(void) {
    if (!gRequireAuth) return;

    /* 预置卡密：网站写入 license 时直接校验，不用手动输 */
    if (gAuthCode.length) {
        AGDoVerify(gAuthCode, ^(BOOL ok, NSDictionary *data, NSString *m) {
            if (ok) { AGPersist(gAuthCode, data); AGHideShield(); }
            else { AGShowActivate(m); }
        });
        return;
    }

    NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
    NSString *saved = [u stringForKey:kCodeKey];
    long long expire = [[u objectForKey:kExpireKey] longLongValue];

    if (saved.length == 0) { AGShowActivate(nil); return; }
    if (expire > 0 && (expire / 1000.0) < [[NSDate date] timeIntervalSince1970]) {
        AGShowActivate(@"激活码已过期，请重新输入激活码");
        return;
    }
    /* 已激活：静默校验（顺带刷新设备数），失败才重新弹 */
    AGDoVerify(saved, ^(BOOL ok, NSDictionary *data, NSString *m) {
        if (ok) { AGPersist(saved, data); AGHideShield(); }
        else { AGShowActivate(m); }
    });
}

#pragma mark - Hook: 启动完成

static IMP gOrigApplicationDidFinishLaunching = NULL;

static void HKUIApplicationApplicationDidFinishLaunching(id self, SEL _cmd, UIApplication *application) {
    if (gOrigApplicationDidFinishLaunching) {
        ((void (*)(id, SEL, UIApplication *))gOrigApplicationDidFinishLaunching)(self, _cmd, application);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ AGStartupCheck(); });
}

#pragma mark - 初始化

__attribute__((constructor)) static void AuthGuardInit(void) {
    @autoreleasepool {
        NSString *path = ABFindConfigJSON(@"AuthGuardConfig");
        if (!path) path = [[NSBundle mainBundle] pathForResource:@"PluginLicense" ofType:@"json"];
        if (path) {
            NSData *data = [NSData dataWithContentsOfFile:path];
            NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if ([cfg isKindOfClass:[NSDictionary class]]) {
                NSString *base = cfg[@"api_base"];
                if ([base isKindOfClass:[NSString class]] && base.length) gApiBase = base;
                NSString *ak = cfg[@"app_key"];
                if ([ak isKindOfClass:[NSString class]] && ak.length) gAppKey = ak;
                NSString *sk = cfg[@"app_secret"];
                if ([sk isKindOfClass:[NSString class]] && sk.length) gAppSecret = sk;
                NSString *code = cfg[@"license"] ?: cfg[@"auth_code"];
                if ([code isKindOfClass:[NSString class]] && code.length) gAuthCode = code;
                if (cfg[@"require_auth"] != nil) gRequireAuth = [cfg[@"require_auth"] boolValue];
                if (cfg[@"bind_device"] != nil) gBindDevice = [cfg[@"bind_device"] boolValue];
                if (cfg[@"block_proxy"] != nil) gBlockProxy = [cfg[@"block_proxy"] boolValue];
                if (cfg[@"block_jailbreak"] != nil) gBlockJailbreak = [cfg[@"block_jailbreak"] boolValue];
            }
        }

        NSLog(@"[AuthGuard] 配置 api=%@ app_key=%@ 预置码=%@ 需要激活=%d",
              gApiBase, gAppKey, gAuthCode.length ? @"有" : @"无", gRequireAuth);

        if (gBlockProxy && AGIsProxy()) NSLog(@"[AuthGuard] ⚠️ 检测到代理环境");
        if (gBlockJailbreak && AGIsJailbroken()) NSLog(@"[AuthGuard] ⚠️ 检测到越狱环境");

        HKRegisterInstance("UIApplication", "applicationDidFinishLaunching:",
                           (IMP)HKUIApplicationApplicationDidFinishLaunching, "v@:@",
                           &gOrigApplicationDidFinishLaunching);

        /* 兜底：某些 App 不触发上面的 hook，靠通知再补一次 */
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            if (!gRequireAuth) return;
            if (gChecking) return;
            if (gAlert && gAlert.presentingViewController) return;
            NSUserDefaults *u = [NSUserDefaults standardUserDefaults];
            NSString *saved = [u stringForKey:kCodeKey];
            long long expire = [[u objectForKey:kExpireKey] longLongValue];
            if (saved.length && (expire == 0 || (expire / 1000.0) > [[NSDate date] timeIntervalSince1970])) {
                if (!gShield) return;   /* 已激活且无遮罩：不打扰 */
            }
            AGStartupCheck();
        }];
    }
}
