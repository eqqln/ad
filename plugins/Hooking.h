/* ============================================================================
 * Hooking.h — 基于 Objective-C runtime 的轻量 hook 原语
 * ----------------------------------------------------------------------------
 * 不依赖 Substrate / 越狱环境；只用 libobjc 的 class_addMethod /
 * method_setImplementation，可在 Xcode iOS SDK 下直接 clang 编译。
 *
 *   HKInstance(cls, @selector(foo:), (IMP)hook_foo, &orig_foo);
 *   HKClass(cls, @selector(bar),     (IMP)hook_bar, &orig_bar);
 * ========================================================================== */
#ifndef AD_HOOKING_H
#define AD_HOOKING_H

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#include <stdlib.h>

/*
 * ABHookMethod
 *  cls          : 目标 Class（由 objc_getClass 取得；Nil 时直接跳过）
 *  sel          : 目标 selector
 *  newImp       : 新的 C 函数实现
 *  origImp      : 保存原 IMP 的指针（可为 NULL）
 *  isClassMethod: YES 表示 + 方法（作用于 metaclass）
 *
 * 1. 方法若继承自父类，只在目标类上 class_addMethod 覆盖，不改父类实现，
 *    避免像 GADBannerView 的 setHidden: 这种继承方法污染所有 UIView。
 * 2. 若当前 IMP 已经是 newImp（延迟重试时），直接跳过，且保留第一次保存的
 *    原 IMP，避免递归调用自己。
 */
static inline BOOL ABHookMethod(Class cls, SEL sel, IMP newImp, IMP *origImp, BOOL isClassMethod) {
    if (cls == Nil || sel == (SEL)0 || newImp == (IMP)0) return NO;

    Class target = isClassMethod ? object_getClass((id)cls) : cls;
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (m == (Method)0) return NO;

    IMP original = method_getImplementation(m);
    if (original == newImp) return NO; /* 已经 hook 过（重试场景） */

    /* 判断该 Method 是否属于目标类自身 */
    unsigned int count = 0;
    Method *list = class_copyMethodList(target, &count);
    BOOL own = NO;
    for (unsigned int i = 0; i < count; i++) {
        if (list[i] == m) { own = YES; break; }
    }
    if (list) free(list);

    if (own) {
        method_setImplementation(m, newImp);
    } else {
        const char *types = method_getTypeEncoding(m);
        if (!class_addMethod(target, sel, newImp, types ? types : "v@:")) {
            method_setImplementation(m, newImp);
        }
    }

    if (origImp && *origImp == (IMP)0) *origImp = original;
    return YES;
}

#define HKInstance(cls, sel, imp, orig) ABHookMethod((cls), (sel), (IMP)(imp), (orig), NO)
#define HKClass(cls, sel, imp, orig)    ABHookMethod((cls), (sel), (IMP)(imp), (orig), YES)

/*
 * 按类名字符串注册（类未加载时安全跳过）。
 * HKRegisterInstance(className, selName, imp, typeEncoding, orig)
 * HKRegisterClass(className, selName, imp, typeEncoding, orig)
 */
static inline BOOL ABRegisterMethod(const char *className, const char *selName,
                                    IMP newImp, const char *types, IMP *origImp, BOOL isClassMethod) {
    if (!className || !selName || !newImp) return NO;
    Class cls = objc_getClass(className);
    if (cls == Nil) return NO;
    SEL sel = sel_registerName(selName);
    Method m = isClassMethod ? class_getClassMethod(cls, sel) : class_getInstanceMethod(cls, sel);
    if (m == (Method)0) {
        /* 方法不存在：按给定类型编码新增，避免崩溃 */
        Class target = isClassMethod ? object_getClass((id)cls) : cls;
        return class_addMethod(target, sel, newImp, types ? types : "v@:");
    }
    return ABHookMethod(cls, sel, newImp, origImp, isClassMethod);
}

#define HKRegisterInstance(className, selName, imp, types, orig) \
    ABRegisterMethod((className), (selName), (IMP)(imp), (types), (orig), NO)
#define HKRegisterClass(className, selName, imp, types, orig) \
    ABRegisterMethod((className), (selName), (IMP)(imp), (types), (orig), YES)

/*
 * ABFindConfigJSON — 在 App 主 bundle 根目录按「大小写不敏感」查找配置。
 * 网站注入时写入的文件名取自功能 key（如 adblockConfig.json），而插件里
 * 习惯写 AdBlockConfig.json；这里统一做一次不区分大小写的兜底匹配。
 * 用法：ABFindConfigJSON(@"AdBlockConfig")，找不到返回 nil。
 */
static inline NSString *ABFindConfigJSON(NSString *baseName) {
    if (![baseName isKindOfClass:[NSString class]] || baseName.length == 0) return nil;
    NSBundle *bundle = [NSBundle mainBundle];
    NSString *direct = [bundle pathForResource:baseName ofType:@"json"];
    if (direct) return direct;

    NSString *want = [[baseName stringByAppendingPathExtension:@"json"] lowercaseString];
    NSString *dir = [bundle bundlePath];
    NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *name in items) {
        if ([[name lowercaseString] isEqualToString:want]) {
            return [dir stringByAppendingPathComponent:name];
        }
    }
    return nil;
}

#endif /* AD_HOOKING_H */
