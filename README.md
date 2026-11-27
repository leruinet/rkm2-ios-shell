# VPN43 iOS

一个开关按钮的 iOS VPN：主程序 + PacketTunnel 扩展，扩展里跑 sing-box（Libbox）。

- GitHub Actions（`.github/workflows/build.yml`）编出**未签名** `VPN43-unsigned.ipa`，仓库里**没有**任何服务器配置/密码。
- 配置（`config.json`、规则集、证书）在本机注入到 `Payload/VPN43.app/PlugIns/Tunnel.appex/`，再重签名。
- 不依赖 App Group；主程序运行时读取扩展的实际 Bundle ID，重签名改 ID 也能用。
- 扩展部分精简自 [sing-box-for-apple](https://github.com/SagerNet/sing-box-for-apple)，与 sing-box 一样以 GPLv3 发布。

重签名要求：证书/描述文件必须带 Network Extension（`packet-tunnel-provider`）权限，主程序和扩展都要签，权限见 `signing/`。
