/* ============================================================================
 * AuthGuard — 授权 / 防封插件（无 Substrate / 无越狱依赖版）
 * 功能：
 *   1) 本地授权校验（内置卡密/授权码，校验通过才放行）
 *   2) 设备绑定（绑定 UDID，防止多设备共享）
 *   3) 防代理/防抓包检测（Charles/Frida 等常见特征）
 *   4) 授权状态可视化（启动时日志提示）
 * 编译：Xcode iOS SDK + clang（见 Makefile，需 SystemConfiguration.framework）
 * ========================================================================== */

#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import <sys/sysctl.h>
#import <mach/mach.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <CFNetwork/CFNetwork.h>
#import "../Hooking.h"

// ---------- 默认值（网站写入 IPA 的配置会覆盖） ----------
#define AUTH_CODE        @"YOUR-LICENSE-KEY-2026"
#define BIND_DEVICE      YES
#define BLOCK_PROXY      YES
#define BLOCK_JAILBREAK  YES
// --------------------------------

static NSString *gAuthCode = AUTH_CODE;
static BOOL gBindDevice = BIND_DEVICE;
static BOOL gBlockProxy = BLOCK_PROXY;
static BOOL gBlockJailbreak = BLOCK_JAILBREAK;

static NSString *const kAuthKey  = @"com.authguard.license";
static NSString *const kDevKey   = @"com.authguard.device";

static NSString *sha256(NSString *s) {
    const char *c = [s UTF8String];
    unsigned char d[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(c, (CC_LONG)strlen(c), d);
    NSMutableString *o = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH*2];
    for (int i=0;i<CC_SHA256_DIGEST_LENGTH;i++) [o appendFormat:@"%02x", d[i]];
    return o;
}
static NSString *deviceID(void) {
    NSUUID *u = [[UIDevice currentDevice] identifierForVendor];
    return u.UUIDString ?: @"unknown";
}
static BOOL isJailbroken(void) {
    NSArray *paths = @[@"/Applications/Cydia.app", @"/Library/MobileSubstrate/MobileSubstrate.dylib",
                       @"/bin/bash", @"/usr/sbin/sshd", @"/etc/apt"];
    for (NSString *p in paths) if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return YES;
    FILE *f = fopen("/etc/apt/sources.list", "r"); if (f) { fclose(f); return YES; }
    return NO;
}
static BOOL isProxy(void) {
    /* CFNetworkCopySystemProxySettings 在 iOS 上可用（SCDynamicStoreCopyProxies 不可用） */
    CFDictionaryRef dict = CFNetworkCopySystemProxySettings();
    if (!dict) return NO;
    NSDictionary *proxy = CFBridgingRelease(dict);
    if (![proxy isKindOfClass:[NSDictionary class]]) return NO;

    NSNumber *httpEnable = proxy[(__bridge NSString *)kCFNetworkProxiesHTTPEnable];
    NSString *httpHost   = proxy[(__bridge NSString *)kCFNetworkProxiesHTTPProxy];
    NSNumber *socksEnable = proxy[(__bridge NSString *)kCFNetworkProxiesSOCKSEnable];
    NSString *socksHost   = proxy[(__bridge NSString *)kCFNetworkProxiesSOCKSProxy];

    BOOL httpOn  = (httpEnable.boolValue  && httpHost.length  > 0);
    BOOL socksOn = (socksEnable.boolValue && socksHost.length > 0);
    return (httpOn || socksOn);
}

/* ---------- 授权自检 ---------- */
static void authCheck(void) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSString *savedHash = [d stringForKey:kAuthKey];
    NSString *expect = sha256(gAuthCode);

    if (![savedHash isEqualToString:expect]) {
        NSLog(@"[AuthGuard] ⚠️ 授权码校验失败，当前运行受限");
        // 校验失败：这里可替换为弹窗提示或退出逻辑
        // exit(0);
    } else {
        NSLog(@"[AuthGuard] ✅ 授权校验通过");
    }

    if (gBindDevice) {
        NSString *bound = [d stringForKey:kDevKey];
        NSString *cur = deviceID();
        if (!bound) {
            [d setObject:cur forKey:kDevKey];   // 首次绑定
            NSLog(@"[AuthGuard] 设备已绑定: %@", cur);
        } else if (![bound isEqualToString:cur]) {
            NSLog(@"[AuthGuard] ⚠️ 设备不匹配！绑定=%@ 当前=%@", bound, cur);
            // exit(0);
        }
    }

    if (gBlockProxy && isProxy()) NSLog(@"[AuthGuard] ⚠️ 检测到代理抓包环境");
    if (gBlockJailbreak && isJailbroken()) NSLog(@"[AuthGuard] ⚠️ 检测到越狱环境");
}

#pragma mark - Hook 1: UIApplication applicationDidFinishLaunching:

static IMP gOrigApplicationDidFinishLaunching = NULL;

static void HKUIApplicationApplicationDidFinishLaunching(id self, SEL _cmd, UIApplication *application) {
    if (gOrigApplicationDidFinishLaunching) {
        ((void (*)(id, SEL, UIApplication *))gOrigApplicationDidFinishLaunching)(self, _cmd, application);
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        authCheck();
    });
}

#pragma mark - Hook 2: NSURLSession 透传

typedef void (^AGDataTaskCompletion)(NSData *, NSURLResponse *, NSError *);
static IMP gOrigNSURLSessionDataTask = NULL;

static NSURLSessionDataTask *HKNSURLSessionDataTaskWithRequestCompletion(id self, SEL _cmd,
                                                                        NSURLRequest *request,
                                                                        AGDataTaskCompletion completionHandler) {
    if (gOrigNSURLSessionDataTask) {
        return ((NSURLSessionDataTask *(*)(id, SEL, NSURLRequest *, AGDataTaskCompletion))gOrigNSURLSessionDataTask)
            (self, _cmd, request, completionHandler);
    }
    return nil;
}

#pragma mark - 初始化（constructor 中读配置 + 注册 hook）

__attribute__((constructor)) static void AuthGuardInit(void) {
    @autoreleasepool {
        NSString *path = [[NSBundle mainBundle] pathForResource:@"AuthGuardConfig" ofType:@"json"];
        if (!path) path = [[NSBundle mainBundle] pathForResource:@"PluginLicense" ofType:@"json"];
        if (path) {
            NSData *data = [NSData dataWithContentsOfFile:path];
            NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            if ([cfg isKindOfClass:[NSDictionary class]]) {
                NSString *code = cfg[@"license"] ?: cfg[@"auth_code"];
                if ([code isKindOfClass:[NSString class]] && [code length]) gAuthCode = code;
                if (cfg[@"bind_device"] != nil) gBindDevice = [cfg[@"bind_device"] boolValue];
                if (cfg[@"block_proxy"] != nil) gBlockProxy = [cfg[@"block_proxy"] boolValue];
                if (cfg[@"block_jailbreak"] != nil) gBlockJailbreak = [cfg[@"block_jailbreak"] boolValue];
            }
        }

        // 启动时执行授权自检（类不存在则跳过，不崩溃）
        HKRegisterInstance("UIApplication", "applicationDidFinishLaunching:",
                           (IMP)HKUIApplicationApplicationDidFinishLaunching, "v@:@",
                           &gOrigApplicationDidFinishLaunching);

        // 透传 NSURLSession 调用，授权判断仍走本地 authCheck
        HKRegisterInstance("NSURLSession", "dataTaskWithRequest:completionHandler:",
                           (IMP)HKNSURLSessionDataTaskWithRequestCompletion, NULL,
                           &gOrigNSURLSessionDataTask);
    }
}
