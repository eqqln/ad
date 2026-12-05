/* ============================================================================
 * AntiCrash — 超级防闪退插件（自包含版本，可直接用 Xcode iOS SDK clang 编译）
 * ----------------------------------------------------------------------------
 * 由原 Logos 源码 Tweak.xm.orig 改写而来，功能一一对应：
 *   1) 拦截 exit / _exit / abort / raise / kill 主动自杀        (fishhook)
 *   2) 绕过 ptrace / sysctl(P_TRACED) 反调试                    (fishhook)
 *   3) 绕过 fopen / access / stat / dlopen / system 越狱检测    (fishhook)
 *   4) 绕过 NSFileManager / canOpenURL: / writeToFile: 检测      (HKInstance)
 *   5) 吞掉 NSException raise 与未捕获异常                      (HKInstance/HKClass)
 *   6) NSArray / NSDictionary / NSString 越界与 nil 键保护       (HKInstance)
 *   7) KVC 异常保护                                             (HKInstance)
 *   8) 抑制 NSAssertionHandler 断言                             (objc/runtime)
 *
 * 不再依赖 Substrate / 越狱环境：ObjC 方法用 ../Hooking.h 的 HKInstance/HKClass
 * 替换 IMP；C 函数用 fishhook rebind_symbols 重绑定。所有新 IMP 都是 static C
 * 函数，签名为 (id self, SEL _cmd, ...)，调原实现使用保存的 IMP 强转。
 *
 * 编译：make（见同目录 Makefile），产出 arm64 dylib，注入 IPA 即可生效。
 * ========================================================================== */

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <signal.h>
#import <dlfcn.h>
#import <unistd.h>
#import <sys/types.h>
#import <sys/stat.h>
#import <sys/sysctl.h>
#import <sys/proc.h>
#import <stdarg.h>
#import <string.h>
#import <stdlib.h>
#import <stdio.h>

#import "../Hooking.h"
#import "fishhook/fishhook.h"

/* ---------- 默认开关（网站 anticrashConfig.json 可逐项覆盖） ---------- */
static BOOL gSwallowNSException = YES;   // 吞掉未捕获 NSException 与 raise
static BOOL gBlockJailbreak     = YES;   // 绕过越狱/注入环境检测
static BOOL gBlockDebugger      = YES;   // 绕过 ptrace / sysctl 调试检测
static BOOL gBlockSuicide       = YES;   // 拦截 exit/abort/raise/kill 主动自杀
static BOOL gSafeCollections    = YES;   // 数组越界 / 字典 nil 键保护
static BOOL gSafeKVC            = YES;   // KVC 异常保护
static BOOL gSuppressAsserts    = YES;   // 抑制 NSAssertionHandler 断言
static BOOL gLogEnabled         = NO;    // 是否 NSLog 记录（调试用）
/* ---------------------------------------------------------------------- */

#define ACLog(fmt, ...) do { if (gLogEnabled) NSLog(@"[AntiCrash] " fmt, ##__VA_ARGS__); } while (0)

/* ---------- 越狱 / 注入特征路径 ---------- */
static NSArray *ACJBPaths(void) {
    static NSArray *paths = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        paths = @[
            @"/Applications/Cydia.app", @"/Applications/Sileo.app",
            @"/Applications/Zebra.app", @"/Applications/Substitute.app",
            @"/Library/MobileSubstrate/MobileSubstrate.dylib",
            @"/Library/Substitution/Substitute.dylib",
            @"/Library/LaunchDaemons/com.saurik.Cydia.Startup.plist",
            @"/var/lib/dpkg", @"/private/var/lib/dpkg", @"/var/lib/apt",
            @"/private/var/lib/apt", @"/var/cache/apt", @"/etc/apt",
            @"/usr/sbin/sshd", @"/usr/bin/ssh", @"/bin/bash",
            @"/var/stash", @"/var/jb", @"/private/var/jb", @"/opt/procursus",
            @"/private/var/tmp/cydia.log", @"/var/mobile/Library/SBSettings",
            @"/usr/libexec/sftp-server", @"/usr/bin/gdb", @"/usr/bin/ldid"
        ];
    });
    return paths;
}

static BOOL ACIsJBPath(NSString *path) {
    if (!gBlockJailbreak || path.length == 0) return NO;
    for (NSString *p in ACJBPaths()) {
        if ([path hasPrefix:p] || [path rangeOfString:p].location != NSNotFound) return YES;
    }
    return NO;
}

static BOOL ACIsJBPathUTF8(const char *path) {
    if (!gBlockJailbreak || !path) return NO;
    NSString *s = [NSString stringWithUTF8String:path];
    return ACIsJBPath(s);
}

static BOOL ACIsJBScheme(NSString *scheme) {
    if (!gBlockJailbreak || scheme.length == 0) return NO;
    static NSArray *schemes = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        schemes = @[@"cydia", @"sileo", @"zbra", @"apt", @"filza", @"ices",
                    @"installer", @"undecimus", @"chimera", @"saigon", @"meridian"];
    });
    return [schemes containsObject:scheme.lowercaseString];
}

/* ---------- 读取网站写入的配置 ---------- */
static void ACLoadConfig(void) {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"anticrashConfig" ofType:@"json"];
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    NSDictionary *cfg = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    if (![cfg isKindOfClass:[NSDictionary class]]) return;

    if (cfg[@"swallow_ns_exception"]) gSwallowNSException = [cfg[@"swallow_ns_exception"] boolValue];
    if (cfg[@"block_jailbreak"])     gBlockJailbreak     = [cfg[@"block_jailbreak"] boolValue];
    if (cfg[@"block_debugger"])      gBlockDebugger      = [cfg[@"block_debugger"] boolValue];
    if (cfg[@"block_suicide"])       gBlockSuicide       = [cfg[@"block_suicide"] boolValue];
    if (cfg[@"safe_collections"])    gSafeCollections    = [cfg[@"safe_collections"] boolValue];
    if (cfg[@"safe_kvc"])            gSafeKVC            = [cfg[@"safe_kvc"] boolValue];
    if (cfg[@"suppress_asserts"])    gSuppressAsserts    = [cfg[@"suppress_asserts"] boolValue];
    if (cfg[@"log"])                 gLogEnabled         = [cfg[@"log"] boolValue];
}

/* ==========================================================================
 * 1. 拦截「主动自杀」：exit / _exit / abort / raise / kill
 * ========================================================================== */
static void (*orig_exit)(int);
static void AC_exit(int code) {
    if (gBlockSuicide) { ACLog(@"拦截 exit(%d)", code); return; }
    orig_exit(code);
}

static void (*orig__exit)(int);
static void AC__exit(int code) {
    if (gBlockSuicide) { ACLog(@"拦截 _exit(%d)", code); return; }
    orig__exit(code);
}

static void (*orig_abort)(void);
static void AC_abort(void) {
    if (gBlockSuicide) { ACLog(@"拦截 abort()"); return; }
    orig_abort();
}

static int (*orig_raise)(int);
static int AC_raise(int sig) {
    if (gBlockSuicide) { ACLog(@"拦截 raise(%d)", sig); return 0; }
    return orig_raise(sig);
}

static int (*orig_kill)(pid_t, int);
static int AC_kill(pid_t pid, int sig) {
    if (gBlockSuicide && (pid == getpid() || pid == -1 || pid == 0)) {
        ACLog(@"拦截 kill(%d, %d)", pid, sig);
        return 0;
    }
    return orig_kill(pid, sig);
}

/* ==========================================================================
 * 2. 绕过反调试：ptrace / sysctl(P_TRACED)
 * ========================================================================== */
extern int ptrace(int request, pid_t pid, caddr_t addr, int data);

static int (*orig_ptrace)(int, pid_t, caddr_t, int);
static int AC_ptrace(int request, pid_t pid, caddr_t addr, int data) {
    if (gBlockDebugger && (request == 31 /* PT_DENY_ATTACH */ || request == 10 /* PT_ATTACH */)) {
        ACLog(@"拦截 ptrace(%d)", request);
        return 0;
    }
    return orig_ptrace ? orig_ptrace(request, pid, addr, data) : 0;
}

static int (*orig_sysctl)(int *, u_int, void *, size_t *, void *, size_t);
static int AC_sysctl(int *name, u_int namelen, void *oldp, size_t *oldlenp, void *newp, size_t newlen) {
    int r = orig_sysctl ? orig_sysctl(name, namelen, oldp, oldlenp, newp, newlen) : -1;
    if (gBlockDebugger && r == 0 && oldp && namelen >= 4 &&
        name[0] == CTL_KERN && name[1] == KERN_PROC) {
        if (name[2] == KERN_PROC_PID && oldlenp && *oldlenp >= sizeof(struct kinfo_proc)) {
            ((struct kinfo_proc *)oldp)->kp_proc.p_flag &= ~P_TRACED;
        } else if (name[2] == KERN_PROC_ALL && oldlenp) {
            struct kinfo_proc *list = (struct kinfo_proc *)oldp;
            size_t n = *oldlenp / sizeof(struct kinfo_proc);
            for (size_t i = 0; i < n; i++) list[i].kp_proc.p_flag &= ~P_TRACED;
        }
    }
    return r;
}

/* ==========================================================================
 * 3. 绕过越狱/注入检测：文件访问类 C 函数
 * ========================================================================== */
static FILE *(*orig_fopen)(const char *, const char *);
static FILE *AC_fopen(const char *path, const char *mode) {
    if (ACIsJBPathUTF8(path)) return NULL;
    return orig_fopen(path, mode);
}

static int (*orig_access)(const char *, int);
static int AC_access(const char *path, int mode) {
    if (ACIsJBPathUTF8(path)) return -1;
    return orig_access(path, mode);
}

static int (*orig_stat)(const char *, struct stat *);
static int AC_stat(const char *path, struct stat *buf) {
    if (ACIsJBPathUTF8(path)) return -1;
    return orig_stat(path, buf);
}

static void *(*orig_dlopen)(const char *, int);
static void *AC_dlopen(const char *path, int mode) {
    if (ACIsJBPathUTF8(path)) return NULL;
    return orig_dlopen(path, mode);
}

static int (*orig_system)(const char *);
static int AC_system(const char *cmd) {
    if (gBlockJailbreak && cmd &&
        (strstr(cmd, "sshd") || strstr(cmd, "dpkg") || strstr(cmd, "apt") ||
         strstr(cmd, "cydia") || strstr(cmd, "sileo"))) return -1;
    return orig_system(cmd);
}

/* ==========================================================================
 * 4. Foundation 层越狱检测绕过（HKInstance + static C IMP）
 * ========================================================================== */

/* ---- NSFileManager ---- */
static IMP orig_NSFM_fileExistsAtPath = NULL;
static BOOL AC_NSFM_fileExistsAtPath(id self, SEL _cmd, NSString *path) {
    if (ACIsJBPath(path)) return NO;
    return ((BOOL (*)(id, SEL, NSString *))orig_NSFM_fileExistsAtPath)(self, _cmd, path);
}

static IMP orig_NSFM_fileExistsAtPathIsDirectory = NULL;
static BOOL AC_NSFM_fileExistsAtPathIsDirectory(id self, SEL _cmd, NSString *path, BOOL *isDirectory) {
    if (ACIsJBPath(path)) { if (isDirectory) *isDirectory = NO; return NO; }
    return ((BOOL (*)(id, SEL, NSString *, BOOL *))orig_NSFM_fileExistsAtPathIsDirectory)(self, _cmd, path, isDirectory);
}

static IMP orig_NSFM_isReadableFileAtPath = NULL;
static BOOL AC_NSFM_isReadableFileAtPath(id self, SEL _cmd, NSString *path) {
    if (ACIsJBPath(path)) return NO;
    return ((BOOL (*)(id, SEL, NSString *))orig_NSFM_isReadableFileAtPath)(self, _cmd, path);
}

static IMP orig_NSFM_isWritableFileAtPath = NULL;
static BOOL AC_NSFM_isWritableFileAtPath(id self, SEL _cmd, NSString *path) {
    if (ACIsJBPath(path)) return NO;
    return ((BOOL (*)(id, SEL, NSString *))orig_NSFM_isWritableFileAtPath)(self, _cmd, path);
}

static IMP orig_NSFM_isExecutableFileAtPath = NULL;
static BOOL AC_NSFM_isExecutableFileAtPath(id self, SEL _cmd, NSString *path) {
    if (ACIsJBPath(path)) return NO;
    return ((BOOL (*)(id, SEL, NSString *))orig_NSFM_isExecutableFileAtPath)(self, _cmd, path);
}

/* ---- UIApplication ---- */
static IMP orig_UIApp_canOpenURL = NULL;
static BOOL AC_UIApp_canOpenURL(id self, SEL _cmd, NSURL *url) {
    if (ACIsJBScheme(url.scheme)) return NO;
    return ((BOOL (*)(id, SEL, NSURL *))orig_UIApp_canOpenURL)(self, _cmd, url);
}

/* ---- NSString writeToFile:atomically:encoding:error: ---- */
static IMP orig_NSString_writeToFile = NULL;
static BOOL AC_NSString_writeToFile(id self, SEL _cmd, NSString *path, BOOL useAuxiliaryFile,
                                    NSStringEncoding enc, NSError **error) {
    if (ACIsJBPath(path)) {
        if (error) *error = [NSError errorWithDomain:@"NSCocoaErrorDomain" code:513 userInfo:nil];
        return NO;
    }
    return ((BOOL (*)(id, SEL, NSString *, BOOL, NSStringEncoding, NSError **))orig_NSString_writeToFile)(
        self, _cmd, path, useAuxiliaryFile, enc, error);
}

/* ==========================================================================
 * 5. 异常兜底：吞掉会直接导致闪退的 NSException
 * ========================================================================== */

/* +[NSException raise:format:arguments:]：va_list 直接透传给原实现，ARC 下无需所有权处理 */
static IMP orig_NSException_raiseFormatArguments = NULL;
static void AC_NSException_raiseFormatArguments(id self, SEL _cmd, NSString *name,
                                                NSString *format, va_list argList) {
    if (gSwallowNSException) {
        ACLog(@"吞掉异常 raise: %@", name);
        return;
    }
    ((void (*)(id, SEL, NSString *, NSString *, va_list))orig_NSException_raiseFormatArguments)(
        self, _cmd, name, format, argList);
}

/* -[NSException raise] */
static IMP orig_NSException_raise = NULL;
static void AC_NSException_raise(id self, SEL _cmd) {
    if (gSwallowNSException) {
        ACLog(@"吞掉异常 raise: %@", [(NSException *)self name]);
        return;
    }
    ((void (*)(id, SEL))orig_NSException_raise)(self, _cmd);
}

static void ACUncaughtHandler(NSException *exception) {
    ACLog(@"未捕获异常（已记录，无法安全继续）: %@ - %@", exception.name, exception.reason);
}

/* ==========================================================================
 * 6. 集合 / 字符串越界保护（HKInstance + static C IMP）
 * ========================================================================== */

/* ---- NSArray ---- */
static IMP orig_NSArray_objectAtIndex = NULL;
static id AC_NSArray_objectAtIndex(id self, SEL _cmd, NSUInteger index) {
    if (gSafeCollections && index >= [(NSArray *)self count]) { ACLog(@"数组越界已拦截"); return nil; }
    return ((id (*)(id, SEL, NSUInteger))orig_NSArray_objectAtIndex)(self, _cmd, index);
}

static IMP orig_NSArray_objectAtIndexedSubscript = NULL;
static id AC_NSArray_objectAtIndexedSubscript(id self, SEL _cmd, NSUInteger index) {
    if (gSafeCollections && index >= [(NSArray *)self count]) return nil;
    return ((id (*)(id, SEL, NSUInteger))orig_NSArray_objectAtIndexedSubscript)(self, _cmd, index);
}

/* ---- NSMutableArray ---- */
static IMP orig_NSMutableArray_objectAtIndex = NULL;
static id AC_NSMutableArray_objectAtIndex(id self, SEL _cmd, NSUInteger index) {
    if (gSafeCollections && index >= [(NSArray *)self count]) return nil;
    return ((id (*)(id, SEL, NSUInteger))orig_NSMutableArray_objectAtIndex)(self, _cmd, index);
}

static IMP orig_NSMutableArray_removeObjectAtIndex = NULL;
static void AC_NSMutableArray_removeObjectAtIndex(id self, SEL _cmd, NSUInteger index) {
    if (gSafeCollections && index >= [(NSArray *)self count]) return;
    ((void (*)(id, SEL, NSUInteger))orig_NSMutableArray_removeObjectAtIndex)(self, _cmd, index);
}

static IMP orig_NSMutableArray_insertObjectAtIndex = NULL;
static void AC_NSMutableArray_insertObjectAtIndex(id self, SEL _cmd, id obj, NSUInteger index) {
    if (gSafeCollections && index > [(NSArray *)self count]) return;
    ((void (*)(id, SEL, id, NSUInteger))orig_NSMutableArray_insertObjectAtIndex)(self, _cmd, obj, index);
}

static IMP orig_NSMutableArray_replaceObjectAtIndex = NULL;
static void AC_NSMutableArray_replaceObjectAtIndex(id self, SEL _cmd, NSUInteger index, id obj) {
    if (gSafeCollections && index >= [(NSArray *)self count]) return;
    ((void (*)(id, SEL, NSUInteger, id))orig_NSMutableArray_replaceObjectAtIndex)(self, _cmd, index, obj);
}

/* ---- NSDictionary ---- */
static IMP orig_NSDictionary_objectForKey = NULL;
static id AC_NSDictionary_objectForKey(id self, SEL _cmd, id key) {
    if (gSafeCollections && key == nil) return nil;
    return ((id (*)(id, SEL, id))orig_NSDictionary_objectForKey)(self, _cmd, key);
}

static IMP orig_NSDictionary_objectForKeyedSubscript = NULL;
static id AC_NSDictionary_objectForKeyedSubscript(id self, SEL _cmd, id key) {
    if (gSafeCollections && key == nil) return nil;
    return ((id (*)(id, SEL, id))orig_NSDictionary_objectForKeyedSubscript)(self, _cmd, key);
}

/* ---- NSMutableDictionary ---- */
static IMP orig_NSMutableDictionary_setObjectForKey = NULL;
static void AC_NSMutableDictionary_setObjectForKey(id self, SEL _cmd, id obj, id key) {
    if (gSafeCollections && key == nil) return;
    if (gSafeCollections && obj == nil) {
        [(NSMutableDictionary *)self removeObjectForKey:key];
        return;
    }
    ((void (*)(id, SEL, id, id))orig_NSMutableDictionary_setObjectForKey)(self, _cmd, obj, key);
}

static IMP orig_NSMutableDictionary_removeObjectForKey = NULL;
static void AC_NSMutableDictionary_removeObjectForKey(id self, SEL _cmd, id key) {
    if (gSafeCollections && key == nil) return;
    ((void (*)(id, SEL, id))orig_NSMutableDictionary_removeObjectForKey)(self, _cmd, key);
}

/* ---- NSString 越界保护 ---- */
static IMP orig_NSString_substringFromIndex = NULL;
static NSString *AC_NSString_substringFromIndex(id self, SEL _cmd, NSUInteger from) {
    if (gSafeCollections && from > [(NSString *)self length]) return @"";
    return ((NSString *(*)(id, SEL, NSUInteger))orig_NSString_substringFromIndex)(self, _cmd, from);
}

static IMP orig_NSString_substringToIndex = NULL;
static NSString *AC_NSString_substringToIndex(id self, SEL _cmd, NSUInteger to) {
    if (gSafeCollections && to > [(NSString *)self length]) return self;
    return ((NSString *(*)(id, SEL, NSUInteger))orig_NSString_substringToIndex)(self, _cmd, to);
}

static IMP orig_NSString_substringWithRange = NULL;
static NSString *AC_NSString_substringWithRange(id self, SEL _cmd, NSRange range) {
    if (gSafeCollections && (range.location == NSNotFound || NSMaxRange(range) > [(NSString *)self length])) return @"";
    return ((NSString *(*)(id, SEL, NSRange))orig_NSString_substringWithRange)(self, _cmd, range);
}

static IMP orig_NSString_characterAtIndex = NULL;
static unichar AC_NSString_characterAtIndex(id self, SEL _cmd, NSUInteger index) {
    if (gSafeCollections && index >= [(NSString *)self length]) return 0;
    return ((unichar (*)(id, SEL, NSUInteger))orig_NSString_characterAtIndex)(self, _cmd, index);
}

/* ==========================================================================
 * 7. KVC 异常保护（HKInstance + static C IMP）
 * ========================================================================== */
static IMP orig_NSObject_setValueForKey = NULL;
static void AC_NSObject_setValueForKey(id self, SEL _cmd, id value, NSString *key) {
    if (!gSafeKVC) {
        ((void (*)(id, SEL, id, NSString *))orig_NSObject_setValueForKey)(self, _cmd, value, key);
        return;
    }
    @try {
        ((void (*)(id, SEL, id, NSString *))orig_NSObject_setValueForKey)(self, _cmd, value, key);
    } @catch (NSException *e) {
        ACLog(@"KVC 异常已抑制: %@", e.reason);
    }
}

static IMP orig_NSObject_valueForKey = NULL;
static id AC_NSObject_valueForKey(id self, SEL _cmd, NSString *key) {
    if (!gSafeKVC) return ((id (*)(id, SEL, NSString *))orig_NSObject_valueForKey)(self, _cmd, key);
    @try {
        return ((id (*)(id, SEL, NSString *))orig_NSObject_valueForKey)(self, _cmd, key);
    } @catch (NSException *e) {
        ACLog(@"KVC 异常已抑制: %@", e.reason);
        return nil;
    }
}

/* ==========================================================================
 * 8. 断言抑制：自定义 NSAssertionHandler，只记日志不杀进程
 *    两个 variadic 方法同样用 static C IMP 实现（可变参数无需读取，直接忽略）。
 * ========================================================================== */
static void AC_handleFailureInMethod(id self, SEL _cmd, SEL selector, id object,
                                     NSString *fileName, NSInteger line, NSString *format, ...) {
    ACLog(@"断言已抑制: %@", NSStringFromSelector(selector));
}

static void AC_handleFailureInFunction(id self, SEL _cmd, NSString *functionName,
                                       NSString *fileName, NSInteger line, NSString *format, ...) {
    ACLog(@"断言已抑制: %@", functionName);
}

/* ==========================================================================
 * 安装：配置加载 + fishhook C 函数重绑定 + ObjC 方法 hook + 断言处理器
 * ========================================================================== */
__attribute__((constructor)) static void ACInit(void) {
    @autoreleasepool {
        /* 1. 先读配置，后续所有 hook 都依据开关工作 */
        ACLoadConfig();

        /* 2. 未捕获异常处理器 */
        NSSetUncaughtExceptionHandler(&ACUncaughtHandler);

        /* 3. C 函数重绑定（fishhook） */
        rebind_symbols((struct rebinding[]){
            {"exit",   (void *)AC_exit,   (void **)&orig_exit},
            {"_exit",  (void *)AC__exit,  (void **)&orig__exit},
            {"abort",  (void *)AC_abort,  (void **)&orig_abort},
            {"raise",  (void *)AC_raise,  (void **)&orig_raise},
            {"kill",   (void *)AC_kill,   (void **)&orig_kill},
            {"ptrace", (void *)AC_ptrace, (void **)&orig_ptrace},
            {"sysctl", (void *)AC_sysctl, (void **)&orig_sysctl},
            {"fopen",  (void *)AC_fopen,  (void **)&orig_fopen},
            {"access", (void *)AC_access, (void **)&orig_access},
            {"stat",   (void *)AC_stat,   (void **)&orig_stat},
            {"dlopen", (void *)AC_dlopen, (void **)&orig_dlopen},
            {"system", (void *)AC_system, (void **)&orig_system},
        }, 12);

        /* 4. ObjC 方法 hook：NSFileManager */
        HKInstance([NSFileManager class], @selector(fileExistsAtPath:),
                   (IMP)AC_NSFM_fileExistsAtPath, &orig_NSFM_fileExistsAtPath);
        HKInstance([NSFileManager class], @selector(fileExistsAtPath:isDirectory:),
                   (IMP)AC_NSFM_fileExistsAtPathIsDirectory, &orig_NSFM_fileExistsAtPathIsDirectory);
        HKInstance([NSFileManager class], @selector(isReadableFileAtPath:),
                   (IMP)AC_NSFM_isReadableFileAtPath, &orig_NSFM_isReadableFileAtPath);
        HKInstance([NSFileManager class], @selector(isWritableFileAtPath:),
                   (IMP)AC_NSFM_isWritableFileAtPath, &orig_NSFM_isWritableFileAtPath);
        HKInstance([NSFileManager class], @selector(isExecutableFileAtPath:),
                   (IMP)AC_NSFM_isExecutableFileAtPath, &orig_NSFM_isExecutableFileAtPath);

        /* 4. ObjC 方法 hook：UIApplication / NSString */
        HKInstance([UIApplication class], @selector(canOpenURL:),
                   (IMP)AC_UIApp_canOpenURL, &orig_UIApp_canOpenURL);
        HKInstance([NSString class], @selector(writeToFile:atomically:encoding:error:),
                   (IMP)AC_NSString_writeToFile, &orig_NSString_writeToFile);

        /* 5. 异常兜底：NSException（类方法 + 实例方法） */
        HKClass([NSException class], @selector(raise:format:arguments:),
                (IMP)AC_NSException_raiseFormatArguments, &orig_NSException_raiseFormatArguments);
        HKInstance([NSException class], @selector(raise),
                   (IMP)AC_NSException_raise, &orig_NSException_raise);

        /* 6. 集合 / 字符串越界保护 */
        HKInstance([NSArray class], @selector(objectAtIndex:),
                   (IMP)AC_NSArray_objectAtIndex, &orig_NSArray_objectAtIndex);
        HKInstance([NSArray class], @selector(objectAtIndexedSubscript:),
                   (IMP)AC_NSArray_objectAtIndexedSubscript, &orig_NSArray_objectAtIndexedSubscript);
        HKInstance([NSMutableArray class], @selector(objectAtIndex:),
                   (IMP)AC_NSMutableArray_objectAtIndex, &orig_NSMutableArray_objectAtIndex);
        HKInstance([NSMutableArray class], @selector(removeObjectAtIndex:),
                   (IMP)AC_NSMutableArray_removeObjectAtIndex, &orig_NSMutableArray_removeObjectAtIndex);
        HKInstance([NSMutableArray class], @selector(insertObject:atIndex:),
                   (IMP)AC_NSMutableArray_insertObjectAtIndex, &orig_NSMutableArray_insertObjectAtIndex);
        HKInstance([NSMutableArray class], @selector(replaceObjectAtIndex:withObject:),
                   (IMP)AC_NSMutableArray_replaceObjectAtIndex, &orig_NSMutableArray_replaceObjectAtIndex);
        HKInstance([NSDictionary class], @selector(objectForKey:),
                   (IMP)AC_NSDictionary_objectForKey, &orig_NSDictionary_objectForKey);
        HKInstance([NSDictionary class], @selector(objectForKeyedSubscript:),
                   (IMP)AC_NSDictionary_objectForKeyedSubscript, &orig_NSDictionary_objectForKeyedSubscript);
        HKInstance([NSMutableDictionary class], @selector(setObject:forKey:),
                   (IMP)AC_NSMutableDictionary_setObjectForKey, &orig_NSMutableDictionary_setObjectForKey);
        HKInstance([NSMutableDictionary class], @selector(removeObjectForKey:),
                   (IMP)AC_NSMutableDictionary_removeObjectForKey, &orig_NSMutableDictionary_removeObjectForKey);
        HKInstance([NSString class], @selector(substringFromIndex:),
                   (IMP)AC_NSString_substringFromIndex, &orig_NSString_substringFromIndex);
        HKInstance([NSString class], @selector(substringToIndex:),
                   (IMP)AC_NSString_substringToIndex, &orig_NSString_substringToIndex);
        HKInstance([NSString class], @selector(substringWithRange:),
                   (IMP)AC_NSString_substringWithRange, &orig_NSString_substringWithRange);
        HKInstance([NSString class], @selector(characterAtIndex:),
                   (IMP)AC_NSString_characterAtIndex, &orig_NSString_characterAtIndex);

        /* 7. KVC 保护 */
        HKInstance([NSObject class], @selector(setValue:forKey:),
                   (IMP)AC_NSObject_setValueForKey, &orig_NSObject_setValueForKey);
        HKInstance([NSObject class], @selector(valueForKey:),
                   (IMP)AC_NSObject_valueForKey, &orig_NSObject_valueForKey);

        /* 8. 断言抑制：运行时创建 ACAssertionHandler 并安装到当前线程 */
        if (gSuppressAsserts) {
            Class handlerClass = objc_getClass("ACAssertionHandler");
            if (!handlerClass) {
                handlerClass = objc_allocateClassPair([NSAssertionHandler class], "ACAssertionHandler", 0);
                if (handlerClass) {
                    /* SEL:id@ NSString@ NSInteger<q> NSString@ -> v@::@@q@ */
                    class_addMethod(handlerClass,
                                    @selector(handleFailureInMethod:object:file:lineNumber:description:),
                                    (IMP)AC_handleFailureInMethod, "v@::@@q@");
                    /* NSString@ NSString@ NSInteger<q> NSString@ -> v@:@@q@ */
                    class_addMethod(handlerClass,
                                    @selector(handleFailureInFunction:file:lineNumber:description:),
                                    (IMP)AC_handleFailureInFunction, "v@:@@q@");
                    objc_registerClassPair(handlerClass);
                }
            }
            if (handlerClass) {
                NSMutableDictionary *td = [[NSThread currentThread] threadDictionary];
                if (![td objectForKey:@"NSAssertionHandler"]) {
                    [td setObject:[[handlerClass alloc] init] forKey:@"NSAssertionHandler"];
                }
            }
        }

        ACLog(@"AntiCrash 已加载");
    }
}
