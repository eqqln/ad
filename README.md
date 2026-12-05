# IPA 插件编译仓库

本仓库为 IPA 授权中心提供 6 个**自包含** iOS 插件（arm64 dylib）。GitHub Actions 在 macOS runner 上用 Xcode iOS SDK 直接编译，产物自动提交到 `release/` 目录，网站插件库从这里取用。

## 插件清单

| 插件 | 产物 | 说明 |
|---|---|---|
| 01-AppLock | `AppLock.dylib` | 应用密码锁，打开 App 需输入密码 |
| 02-AdBlock | `AdBlock.dylib` | 去广告大全，覆盖主流广告 SDK |
| 03-AuthGuard | `AuthGuard.dylib` | 授权校验 / 防封 |
| 04-BrandKit | `BrandKit.dylib` | 品牌名称 / 域名改写 |
| 05-AntiDebug | `AntiDebug.dylib` | 防调试 / 防抓包 / 越狱检测 |
| 06-AntiCrash | `AntiCrash.dylib` | 超级防闪退（8 层防护） |

## 为什么不用 Theos / Substrate

传统 Theos 插件依赖 `/usr/lib/libsubstrate.dylib`，未越狱设备注入后会因找不到库而闪退。本仓库的插件改用：

- Objective-C 方法 hook → `objc/runtime` 的 `method_setImplementation`
- C 函数 hook → 内置 fishhook `rebind_symbols`
- 签名 → 注入引擎统一 ad-hoc 重签

因此产物只依赖系统框架，上传到网站后可直接注入任意 IPA。

## 本地编译

```bash
bash plugins/build-all.sh
```

需要 macOS + Xcode（含 iphoneos SDK）。

## 自动编译

- 推送到 `main` 或手动运行 Actions → `Build iOS Plugins`
- 编译成功后 `release/*.dylib` 自动提交回仓库
- 网站按 `release/` 目录同步到插件库

## 构建状态

每次推送到 main 会自动编译并回写 release/ 目录。
