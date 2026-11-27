// VPN43 iOS 主程序：一个开关按钮 + 状态 + 出口 IP。服务器地址取自扩展包里注入的 config.json。
// 隧道扩展的 Bundle ID 运行时从 PlugIns 里读，第三方重签名改了 ID 也能连。

import NetworkExtension
import SwiftUI

@main
struct VPN43App: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

@MainActor
final class VPNModel: ObservableObject {
    @Published var status: NEVPNStatus = .invalid
    @Published var message = ""
    @Published var outIP = "-"
    @Published var cnIP = "-"
    @Published var busy = false

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    init() {
        observer = NotificationCenter.default.addObserver(forName: .NEVPNStatusDidChange, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.statusChanged() }
        }
        Task { await load() }
    }

    var connected: Bool { status == .connected }

    var statusText: String {
        switch status {
        case .connected: return "已连接"
        case .connecting: return "正在连接…"
        case .disconnecting: return "正在断开…"
        case .reasserting: return "重新连接中…"
        case .disconnected: return "未连接"
        case .invalid: return "未配置"
        @unknown default: return "未知"
        }
    }

    /// 包里的 packet-tunnel 扩展
    static func tunnelBundle() -> Bundle? {
        guard let dir = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return nil }
        for url in items where url.pathExtension == "appex" {
            guard let b = Bundle(url: url),
                  let ext = b.infoDictionary?["NSExtension"] as? [String: Any],
                  ext["NSExtensionPointIdentifier"] as? String == "com.apple.networkextension.packet-tunnel"
            else { continue }
            return b
        }
        return nil
    }

    static func tunnelBundleID() -> String? { tunnelBundle()?.bundleIdentifier }

    /// 服务器地址从扩展包里的 config.json 读（源码里不写死）
    static let serverAddress: String = {
        guard let url = tunnelBundle()?.url(forResource: "config", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let outs = json["outbounds"] as? [[String: Any]]
        else { return "" }
        return outs.compactMap { $0["server"] as? String }.first ?? ""
    }()

    func load() async {
        do {
            let all = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = all.first
            if let m = manager {
                status = m.connection.status
            } else {
                status = .invalid
            }
            if connected { await checkIP() }
        } catch {
            message = "读取 VPN 配置失败：\(error.localizedDescription)"
        }
    }

    private func prepareManager() async throws -> NETunnelProviderManager {
        guard let extID = Self.tunnelBundleID() else {
            throw NSError(domain: "VPN43", code: 1, userInfo: [NSLocalizedDescriptionKey: "安装包里找不到 VPN 扩展"])
        }
        let m = manager ?? NETunnelProviderManager()
        let proto = (m.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = extID
        proto.serverAddress = Self.serverAddress.isEmpty ? "VPN43" : Self.serverAddress
        proto.disconnectOnSleep = false
        m.protocolConfiguration = proto
        m.localizedDescription = "VPN43"
        m.isEnabled = true
        try await m.saveToPreferences()
        try await m.loadFromPreferences()
        manager = m
        return m
    }

    func toggle() {
        Task {
            busy = true
            defer { busy = false }
            message = ""
            do {
                if status == .connected || status == .connecting || status == .reasserting {
                    manager?.connection.stopVPNTunnel()
                } else {
                    let m = try await prepareManager()
                    try m.connection.startVPNTunnel()
                }
            } catch {
                message = "连接失败：\(error.localizedDescription)"
            }
        }
    }

    private func statusChanged() {
        guard let m = manager else { return }
        let old = status
        status = m.connection.status
        if status == .connected, old != .connected {
            Task { await checkIP() }
        }
        if status == .disconnected {
            outIP = "-"
            cnIP = "-"
            if old == .connecting || old == .connected {
                if #available(iOS 16.0, *) {
                    m.connection.fetchLastDisconnectError { err in
                        if let err {
                            Task { @MainActor in self.message = "已断开：\(err.localizedDescription)" }
                        }
                    }
                }
            }
        }
    }

    func checkIP() async {
        outIP = "检测中…"
        cnIP = "检测中…"
        async let a = fetch("https://api.ipify.org")
        async let b = fetch("https://myip.ipip.net")
        let (o, c) = await (a, b)
        outIP = o
        cnIP = c.replacingOccurrences(of: "当前 IP：", with: "").replacingOccurrences(of: "来自于：", with: "")
    }

    private func fetch(_ s: String) async -> String {
        var req = URLRequest(url: URL(string: s)!, timeoutInterval: 12)
        req.setValue("curl/8", forHTTPHeaderField: "User-Agent")
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        } catch {
            return "失败"
        }
    }
}

struct ContentView: View {
    @StateObject private var vpn = VPNModel()

    private var color: Color {
        switch vpn.status {
        case .connected: return .green
        case .connecting, .reasserting, .disconnecting: return .orange
        default: return .gray
        }
    }

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            Text("VPN43").font(.largeTitle.bold())
            Button(action: vpn.toggle) {
                ZStack {
                    Circle().fill(color.opacity(0.15)).frame(width: 200, height: 200)
                    Circle().stroke(color, lineWidth: 6).frame(width: 200, height: 200)
                    VStack(spacing: 8) {
                        Image(systemName: "power").font(.system(size: 56, weight: .semibold))
                        Text(vpn.connected ? "点击断开" : "点击连接").font(.headline)
                    }
                    .foregroundColor(color)
                }
            }
            .buttonStyle(.plain)
            .disabled(vpn.busy)

            Text("● \(vpn.statusText)").font(.title3.bold()).foregroundColor(color)

            VStack(alignment: .leading, spacing: 10) {
                Text("国外出口：\(vpn.outIP)")
                Text("国内出口：\(vpn.cnIP)").lineLimit(2)
            }
            .font(.body)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
            .padding(.horizontal, 24)

            if vpn.connected {
                Button("刷新出口 IP") { Task { await vpn.checkIP() } }
            }
            if !vpn.message.isEmpty {
                Text(vpn.message).font(.footnote).foregroundColor(.red).multilineTextAlignment(.center).padding(.horizontal, 24)
            }
            Spacer()
            Text(VPNModel.serverAddress.isEmpty ? "安装包缺少配置" : "国内直连 · 国外经 \(VPNModel.serverAddress)")
                .font(.footnote).foregroundColor(.secondary)
        }
        .padding(.bottom, 12)
    }
}
