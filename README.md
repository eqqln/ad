# IPA 插件编译仓库

本仓库为 IPA 授权中心提供 7 个**自包含** iOS 插件（arm64 dylib）。GitHub Actions 在 macOS runner 上用 Xcode iOS SDK 直接编译，产物自动提交到 `release/` 目录，网站插件库从这里取用。

## 插件清单与直接下载

| 插件 | 产物 | 说明 | 下载 |
|---|---|---|---|
| 去广告大全 | `AdBlock.dylib` | 覆盖开屏 / 插屏 / 横幅 / 激励视频 / 网页 / 信息流等主流广告 SDK | [下载](https://github.com/eqqln/ad/raw/main/release/AdBlock.dylib) |
| 超级防闪退 | `AntiCrash.dylib` | 8 层兜底：主动退出拦截、环境检测绕过、异常与越界保护 | [下载](https://github.com/eqqln/ad/raw/main/release/AntiCrash.dylib) |
| 应用密码锁 | `AppLock.dylib` | 打开 App 需输入密码，可设错误次数与锁定时长 | [下载](https://github.com/eqqln/ad/raw/main/release/AppLock.dylib) |
| 品牌信息替换 | `BrandKit.dylib` | 运行时统一替换域名、品牌名、显示名称 | [下载](https://github.com/eqqln/ad/raw/main/release/BrandKit.dylib) |
| 防调试防护 | `AntiDebug.dylib` | 检测调试器附加、Frida、代理抓包、越狱环境 | [下载](https://github.com/eqqln/ad/raw/main/release/AntiDebug.dylib) |
| 授权验证插件 | `AuthGuard.dylib` | 授权码校验 + 设备绑定 + 防代理 / 防越狱；免费用户自动附加 | [下载](https://github.com/eqqln/ad/raw/main/release/AuthGuard.dylib) |
| 滑动返回手势 | `SwipeBack.dylib` | 全屏左滑 / 右滑返回、模态下滑关闭、网页左右前进后退 | [下载](https://github.com/eqqln/ad/raw/main/release/SwipeBack.dylib) |

## 配置文件约定

网站注入 IPA 时，按功能 key 写入 `<key>Config.json` 到 App 根目录，插件运行时读取。文件名**不区分大小写**（插件内用 `ABFindConfigJSON` 兜底匹配）。

| 功能 key | 写入的配置文件 | 主要字段 |
|---|---|---|
| `adblock` | `adblockConfig.json` | `block_view` `block_request` `block_splash` `block_reward` `block_web` `class_keywords` `url_keywords` |
| `anticrash` | `anticrashConfig.json` | `block_suicide` `block_jailbreak` `block_debugger` `swallow_ns_exception` `safe_collections` `safe_kvc` `suppress_asserts` |
| `applock` | `applockConfig.json` | `password` `prompt` `max_fail` `lock_seconds` |
| `brandkit` | `brandkitConfig.json` | `domain` `brand_name` `display_name` `enable` |
| `antidebug` | `antidebugConfig.json` | `check_ptrace` `check_frida` `check_proxy` `check_jailbreak` `kill_on_detect` |
| `authguard` | `authguardConfig.json` | `auth_code` `license` `bind_device` `block_proxy` `block_jailbreak` |
| `swipeback` | `swipebackConfig.json` | `enable` `fullscreen` `swipe_left_back` `swipe_right_back` `webview_gesture` `dismiss_modal` `tab_swipe` `haptic` `edge_width` `exclude_classes` |

另有 `PluginLicense.json` 记录整体授权信息（`license` / `features` / `generated_at`）。

## 为什么不用 Theos / Substrate

传统 Theos 插件依赖 `/usr/lib/libsubstrate.dylib`，未越狱设备注入后会因找不到库而闪退。本仓库的插件改用：

- Objective-C 方法 hook → `objc/runtime` 的 `method_setImplementation` / `class_addMethod`
- C 函数 hook → 内置 fishhook `rebind_symbols`
- 签名 → 注入引擎统一 ad-hoc 重签并重算 page hash

因此产物只依赖系统框架，上传到网站后可直接注入任意 IPA。

## 本地编译

```bash
bash plugins/build-all.sh
```

需要 macOS + Xcode（含 iphoneos SDK）。单个插件失败不会中断，最后汇总成功 / 失败列表。

## 自动编译

- 推送到 `main` 或手动运行 Actions → `Build iOS Plugins`
- 编译成功后 `release/*.dylib` 自动提交回仓库
- 编译失败时回写 `BUILD_ERROR.log`，含完整 clang 输出

## 网站使用流程

1. 登录后台 → **插件授权中心**
2. 上传要处理的 IPA
3. 勾选功能（可单选、可全选），逐个填写该功能的内容
4. 点「生成带所选功能的 IPA」
5. 下载产物直接安装

未开通套餐的用户，生成时自动追加 `AuthGuard.dylib` 并写入授权码；开通套餐且该功能被设为免授权时不再追加。
