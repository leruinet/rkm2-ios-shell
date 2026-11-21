# PumpViz 企业门户 iOS 外壳

一个极薄的 WKWebView 外壳，加载企业门户网页。GitHub Actions 在 macOS 上用 `swiftc` 编一次（不用 Xcode 工程），
PumpViz 服务器给每家企业出包时只换 `Info.plist`（名称 / Bundle ID / 版本 / 屏幕方向）、图标和 `portal.json`，
打成**未签名 .ipa**；企业用自己的苹果证书重签名后安装或分发。

- `Shell.swift`：外壳源码（AppDelegate + SceneDelegate + WebViewController），iOS 15+，arm64。
- `Info.plist.tpl`：Info.plist 模板，服务器出包时替换 `__APP_NAME__` 等占位符。
- `.github/workflows/build.yml`：编译 → 产物 `pumpviz-ios-shell`（`Shell` 可执行文件 + `build.json` 编译信息）；
  另编模拟器版，按「强制横屏 + 电脑版布局」「强制竖屏」各启动一次截图（产物 `sim-shots`）。
- `icon.png`：模拟器测试用图标。

`portal.json`（服务器写入 .app 根目录）：

```json
{"url":"https://www.pumpviz.com/p/acme/","name":"ACME Pumps","hosts":["www.pumpviz.com"],"color":"#1565c0","orientation":"landscape","desktop":true}
```

- `orientation`：`auto` 跟随手机 / `landscape` 强制横屏 / `portrait` 强制竖屏（Info.plist 里服务器也按同一选项限定方向）。
- `desktop`：横屏时网页按电脑版布局。外壳在 UA 里加 `PvLayout/desktop`，网页把视口设为 1280 宽并缩放显示。

更新外壳：改 `Shell.swift` 推送即自动编译；把产物里的 `Shell`、`build.json` 放到 PumpViz 代码库 `PumpTrade/portal-apps/ios-shell/`，随程序发布。
本仓库源码与 PumpViz 代码库 `PumpTrade/portal-apps/ios-shell/` 保持一致。
