/* ============================================================================
 * AntiDebug — 防调试 / 防逆向插件（无 Substrate / 无越狱依赖版）
 * 功能：检测并阻断常见的动态调试、Frida hook、代理抓包行为。
 * 覆盖：ptrace 反调试 / Frida 端口与库特征 / 代理环境 / 越狱环境
 * 编译：Xcode iOS SDK + clang（见 Makefile，需 SystemConfiguration.framework）
 * 注意：检测到风险时默认「记录日志」，取消注释 exit(0) 可改为强制退出。
 * ========================================================================== */

#import <UIKit/UIKit.h>
#import <sys/types.h>
#import <sys/sysctl.h>
#import <sys/socket.h>
/* iOS SDK 不提供 sys/ptrace.h，这里直接声明所需符号与常量 */
#ifndef PT_DENY_ATTACH
#define PT_DENY_ATTACH 31
#endif
extern int ptrace(int _request, pid_t _pid, caddr_t _addr, int _data);
#import <netinet/in.h>
#import <arpa/inet.h>
#import <mach/mach.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <CFNetwork/CFNetwork.h>
#import "../fishhook/fishhook.h"
#import "../Hooking.h"

// ---------- 可配置项 ----------
#define KILL_ON_DETECT   NO     // ★ YES=检测到就直接退出；NO=仅记录日志
#define CHECK_FRIDA      YES
#define CHECK_PROXY      YES
#define CHECK_JAILBREAK  YES
#define CHECK_PTRACE     YES
// --------------------------------

static void bail(NSString *reason) {
    NSLog(@"[AntiDebug] ⚠️ 风险: %@", reason);
#if KILL_ON_DETECT
    exit(0);
#endif
}

static BOOL isFrida(void) {
    // Frida 默认监听 27042 端口
    struct sockaddr_in sa;
    sa.sin_family = AF_INET;
    sa.sin_port = htons(27042);
    inet_pton(AF_INET, "127.0.0.1", &sa.sin_addr);
    int s = socket(AF_INET, SOCK_STREAM, 0);
    int r = connect(s, (struct sockaddr *)&sa, sizeof(sa));
    close(s);
    if (r == 0) return YES;
    // Frida 注入特征库
    int count = 0;
    struct kinfo_proc *list = NULL;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t sz = 0;
    if (sysctl(mib, 4, NULL, &sz, NULL, 0) == 0) {
        list = malloc(sz);
        if (sysctl(mib, 4, list, &sz, NULL, 0) == 0) {
            count = sz / sizeof(struct kinfo_proc);
            for (int i = 0; i < count; i++) {
                NSString *n = [NSString stringWithUTF8String:list[i].kp_proc.p_comm];
                if ([n rangeOfString:@"frida" options:NSCaseInsensitiveSearch].location != NSNotFound) { free(list); return YES; }
            }
        }
        free(list);
    }
    return NO;
}

static BOOL isProxy(void) {
    /* CFNetworkCopySystemProxySettings 在 iOS 上可用（SCDynamicStoreCopyProxies 不可用） */
    CFDictionaryRef dict = CFNetworkCopySystemProxySettings();
    if (!dict) return NO;
    NSDictionary *p = CFBridgingRelease(dict);
    if (![p isKindOfClass:[NSDictionary class]]) return NO;
    NSNumber *http  = p[@"HTTPEnable"];
    NSNumber *https = p[@"HTTPSEnable"];
    NSNumber *socks = p[@"SOCKSEnable"];
    return (http.boolValue || https.boolValue || socks.boolValue);
}

static BOOL isJailbroken(void) {
    NSArray *paths = @[@"/Applications/Cydia.app", @"/usr/sbin/sshd", @"/etc/apt", @"/private/var/lib/apt"];
    for (NSString *p in paths) if ([[NSFileManager defaultManager] fileExistsAtPath:p]) return YES;
    NSError *err = nil;
    [@"jailbreak_test" writeToFile:@"/private/jb_probe.txt" atomically:YES encoding:NSUTF8StringEncoding error:&err];
    if (!err) { [[NSFileManager defaultManager] removeItemAtPath:@"/private/jb_probe.txt" error:nil]; return YES; }
    return NO;
}

#pragma mark - C 函数 hook: ptrace（fishhook）

static int (*gOrigPtrace)(int, pid_t, caddr_t, int) = NULL;

static int HKPtrace(int request, pid_t pid, caddr_t addr, int data) {
    if (request == PT_DENY_ATTACH) return 0; // 吞掉，允许自身调用不被调试器拦截
    return gOrigPtrace ? gOrigPtrace(request, pid, addr, data) : 0;
}

#pragma mark - ObjC hook: UIApplication applicationDidFinishLaunching:

static IMP gOrigApplicationDidFinishLaunching = NULL;

static void HKUIApplicationApplicationDidFinishLaunching(id self, SEL _cmd, UIApplication *application) {
    if (gOrigApplicationDidFinishLaunching) {
        ((void (*)(id, SEL, UIApplication *))gOrigApplicationDidFinishLaunching)(self, _cmd, application);
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (CHECK_PTRACE) {
            // 检测自身是否被 tracer 附加
            struct kinfo_proc info; size_t sz = sizeof(info);
            int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
            if (sysctl(mib, 4, &info, &sz, NULL, 0) == 0 && (info.kp_proc.p_flag & P_TRACED)) bail(@"检测到调试器附加");
        }
        if (CHECK_FRIDA && isFrida()) bail(@"检测到 Frida");
        if (CHECK_PROXY && isProxy()) bail(@"检测到代理抓包");
        if (CHECK_JAILBREAK && isJailbroken()) bail(@"检测到越狱环境");
    });
}

#pragma mark - 初始化（constructor 中注册 hook）

__attribute__((constructor)) static void AntiDebugInit(void) {
    @autoreleasepool {
        // C 函数 hook：用 fishhook 重新绑定 ptrace
        struct rebinding ptraceRebinding = {
            "ptrace",
            (void *)HKPtrace,
            (void **)&gOrigPtrace
        };
        rebind_symbols(&ptraceRebinding, 1);

        // ObjC hook：类不存在时安全跳过
        HKRegisterInstance("UIApplication", "applicationDidFinishLaunching:",
                           (IMP)HKUIApplicationApplicationDidFinishLaunching, "v@:@",
                           &gOrigApplicationDidFinishLaunching);
    }
}
