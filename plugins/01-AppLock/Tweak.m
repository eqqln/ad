/* ============================================================================
 * AppLock — 内容密码锁插件（无 Substrate / 无越狱依赖版）
 * 用途：保护「你的内容」——注入别人的 App 后，打开必须输入你设的密码才能看，
 *       不是限制 App 本身，而是不让别人白看你的东西。
 * 特性：SHA256 密码校验 / 错误次数锁定 / 记住解锁状态 / 密码与提示语由会员账号下发
 * 编译：Xcode iOS SDK + clang（见 Makefile）
 * ========================================================================== */

#import <UIKit/UIKit.h>
#import <CommonCrypto/CommonDigest.h>
#import "../Hooking.h"

// ---------- 默认值（网站会在 IPA 内写 AppLockConfig.json 覆盖） ----------
#define PASSWORD_PLAIN      @"123456"
#define PASSWORD_SHA256     @""
#define LOCK_TITLE          @"内容保护"
#define LOCK_MESSAGE        @"请输入密码查看内容"
#define MAX_FAIL_TIMES      5
#define LOCK_SECONDS        30
#define REMEMBER_UNLOCK     YES
// ------------------------------------------------

static NSString *gPassword = PASSWORD_PLAIN;
static NSString *gPasswordHash = PASSWORD_SHA256;
static NSString *gTitle = LOCK_TITLE;
static NSString *gMessage = LOCK_MESSAGE;
static NSInteger gMaxFail = MAX_FAIL_TIMES;
static NSInteger gLockSeconds = LOCK_SECONDS;
static BOOL gRemember = REMEMBER_UNLOCK;

static NSString *const kDefsKey       = @"com.applock.unlocked";
static NSString *const kFailKey       = @"com.applock.failcount";
static NSString *const kLockUntilKey  = @"com.applock.lockuntil";

static BOOL gUnlocked = NO;
static UIAlertController *gAlert = nil;
static BOOL gLockNotice = NO;
static id gActiveObserver = nil;   /* ARC 下必须持有通知 token，否则观察者会被释放 */
static id gLaunchObserver = nil;

static NSString *sha256(NSString *s) {
    const char *c = [s UTF8String];
    unsigned char d[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(c, (CC_LONG)strlen(c), d);
    NSMutableString *out = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [out appendFormat:@"%02x", d[i]];
    return out;
}

@interface AppLockHelper : NSObject
+ (BOOL)isLockedOut;
+ (void)showLock;
@end

@implementation AppLockHelper

+ (BOOL)isLockedOut {
    NSNumber *until = [[NSUserDefaults standardUserDefaults] objectForKey:kLockUntilKey];
    if (!until) return NO;
    NSTimeInterval t = until.doubleValue;
    if ([[NSDate date] timeIntervalSince1970] < t) return YES;
    [[NSUserDefaults standardUserDefaults] removeObjectForKey:kLockUntilKey];
    [[NSUserDefaults standardUserDefaults] setInteger:0 forKey:kFailKey];
    return NO;
}

+ (void)showLock {
    if (gUnlocked && gRemember) return;
    if (gAlert && gAlert.presentingViewController) return;

    UIWindow *window = [[UIApplication sharedApplication] keyWindow];
    UIViewController *root = window.rootViewController;
    if (!root) return;

    /* 错误次数超限：明确告诉用户还要等多久，而不是静默无反应 */
    if ([self isLockedOut]) {
        if (gLockNotice) return;
        gLockNotice = YES;
        NSNumber *until = [[NSUserDefaults standardUserDefaults] objectForKey:kLockUntilKey];
        double left = until.doubleValue - [[NSDate date] timeIntervalSince1970];
        if (left < 0) left = 0;
        UIAlertController *notice = [UIAlertController alertControllerWithTitle:@"已锁定"
            message:[NSString stringWithFormat:@"密码错误次数过多，请 %.0f 秒后再试", left]
            preferredStyle:UIAlertControllerStyleAlert];
        [notice addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault
            handler:^(UIAlertAction *a) { gLockNotice = NO; }]];
        [root presentViewController:notice animated:NO completion:nil];
        return;
    }
    gLockNotice = NO;

    gAlert = [UIAlertController alertControllerWithTitle:gTitle
                                                 message:gMessage
                                          preferredStyle:UIAlertControllerStyleAlert];
    [gAlert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.secureTextEntry = YES;
        tf.placeholder = @"密码";
        tf.returnKeyType = UIReturnKeyDone;
    }];

    UIAlertAction *ok = [UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *input = gAlert.textFields.firstObject.text ?: @"";
        /* 优先用网站下发的 SHA256（64 位 hex）；没有则退回内置明文密码 */
        BOOL okPw = gPasswordHash.length == 64
                  ? [sha256(input) isEqualToString:[gPasswordHash lowercaseString]]
                  : [sha256(input) isEqualToString:sha256(gPassword)];
        if (okPw) {
            gUnlocked = YES;
            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kDefsKey];
            [[NSUserDefaults standardUserDefaults] setInteger:0 forKey:kFailKey];
            gAlert = nil;
        } else {
            NSInteger fail = [[NSUserDefaults standardUserDefaults] integerForKey:kFailKey] + 1;
            [[NSUserDefaults standardUserDefaults] setInteger:fail forKey:kFailKey];
            if (fail >= gMaxFail) {
                NSTimeInterval until = [[NSDate date] timeIntervalSince1970] + gLockSeconds;
                [[NSUserDefaults standardUserDefaults] setDouble:until forKey:kLockUntilKey];
                gAlert = nil;
                [self showLock]; // 重弹，显示锁定提示
            } else {
                gAlert = nil;
                [self showLock]; // 重弹，继续输入
            }
        }
    }];
    [gAlert addAction:ok];
    [root presentViewController:gAlert animated:NO completion:nil];
}
@end

#pragma mark - Hook: UIResponder applicationDidBecomeActive:

static IMP gOrigUIResponderDidBecomeActive = NULL;

/* 新 IMP：static C 函数，原实现用保存的 IMP 强转调用 */
static void HKUIResponderApplicationDidBecomeActive(id self, SEL _cmd, UIApplication *application) {
    if (gOrigUIResponderDidBecomeActive) {
        ((void (*)(id, SEL, UIApplication *))gOrigUIResponderDidBecomeActive)(self, _cmd, application);
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [AppLockHelper showLock];
    });
}

#pragma mark - 初始化（constructor 中读配置 + 注册 hook）

__attribute__((constructor)) static void AppLockInit(void) {
    @autoreleasepool {
        // 读取网站写入 IPA 的 AppLockConfig.json，按每个 App 单独配置
        NSString *cfgPath = ABFindConfigJSON(@"AppLockConfig");
        if (cfgPath) {
            NSData *cfgData = [NSData dataWithContentsOfFile:cfgPath];
            NSDictionary *cfg = cfgData ? [NSJSONSerialization JSONObjectWithData:cfgData options:0 error:nil] : nil;
            if ([cfg isKindOfClass:[NSDictionary class]]) {
                if ([cfg[@"password_sha256"] isKindOfClass:[NSString class]] && [cfg[@"password_sha256"] length]) gPasswordHash = cfg[@"password_sha256"];
                if ([cfg[@"password"] isKindOfClass:[NSString class]] && [cfg[@"password"] length]) gPassword = cfg[@"password"];
                if ([cfg[@"prompt"] isKindOfClass:[NSString class]] && [cfg[@"prompt"] length]) gMessage = cfg[@"prompt"];
                if (cfg[@"max_fail"]) gMaxFail = [cfg[@"max_fail"] integerValue];
                if (cfg[@"lock_seconds"]) gLockSeconds = [cfg[@"lock_seconds"] integerValue];
                if (cfg[@"remember"]) gRemember = [cfg[@"remember"] boolValue];
            }
        }

        // 主触发：App 激活（首次启动 + 从后台回来都会发此通知）
        gActiveObserver = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [AppLockHelper showLock];
            });
        }];

        // 补充触发：窗口就绪后再补一次，防止启动时 keyWindow 未就绪导致首次不弹
        gLaunchObserver = [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [AppLockHelper showLock];
            });
        }];

        // 补充 hook：UIResponder 不存在该类时跳过；方法不存在时新增（返回空原 IMP）
        HKRegisterInstance("UIResponder", "applicationDidBecomeActive:",
                           (IMP)HKUIResponderApplicationDidBecomeActive, "v@:@",
                           &gOrigUIResponderDidBecomeActive);
    }
}
