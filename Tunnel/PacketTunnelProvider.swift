// VPN43 iOS 隧道扩展：用 sing-box（Libbox）跑扩展包里自带的 config.json。
// 精简自 sing-box-for-apple（GPLv3）的 ExtensionProvider / ExtensionPlatformInterface，只保留 iOS 需要的部分。
// 配置、规则集、服务器证书在编译后才放进本扩展包（不进源码仓库）；config.json 里的 {BUNDLE} 运行时替换成本包路径。
// 不依赖 App Group：第三方重签名改了 Bundle ID 也能用。

import Foundation
import Libbox
import Network
import NetworkExtension
import os.log

private let log = Logger(subsystem: "vpn43", category: "tunnel")

class PacketTunnelProvider: NEPacketTunnelProvider {
    private var commandServer: LibboxCommandServer?
    private lazy var platform = PlatformInterface(self)

    override func startTunnel(options _: [String: NSObject]?) async throws {
        let fm = FileManager.default
        // 扩展自己的沙盒目录；命令服务走 127.0.0.1 TCP，避免 unix socket 路径超长
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("vpn43", isDirectory: true)
        let working = base.appendingPathComponent("Working", isDirectory: true)
        let temp = fm.temporaryDirectory.appendingPathComponent("vpn43", isDirectory: true)
        for d in [base, working, temp] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true)
        }

        guard let configURL = Bundle.main.url(forResource: "config", withExtension: "json"),
              var config = try? String(contentsOf: configURL, encoding: .utf8)
        else {
            throw tunnelError("安装包里缺少 config.json（编译后需注入配置）")
        }
        config = config.replacingOccurrences(of: "{BUNDLE}", with: Bundle.main.bundlePath)

        let setup = LibboxSetupOptions()
        setup.basePath = base.path
        setup.workingPath = working.path
        setup.tempPath = temp.path
        setup.logMaxLines = 1000
        setup.crashReportSource = "NetworkExtension"
        setup.oomKillerEnabled = true
        setup.commandServerListenPort = 23943
        setup.commandServerSecret = UUID().uuidString
        var err: NSError?
        LibboxSetup(setup, &err)
        if let err {
            throw tunnelError("初始化失败：\(err.localizedDescription)")
        }

        var serverErr: NSError?
        let server = LibboxNewCommandServer(platform, platform, &serverErr)
        if let serverErr {
            throw tunnelError("创建命令服务失败：\(serverErr.localizedDescription)")
        }
        guard let server else {
            throw tunnelError("创建命令服务失败")
        }
        commandServer = server
        do {
            try server.start()
            try server.startOrReloadService(config, options: LibboxOverrideOptions())
        } catch {
            throw tunnelError("启动失败：\(error.localizedDescription)")
        }
        log.info("tunnel started")
    }

    override func stopTunnel(with _: NEProviderStopReason) async {
        if let server = commandServer {
            try? server.closeService()
            platform.reset()
            try? await Task.sleep(nanoseconds: 100 * NSEC_PER_MSEC)
            server.close()
        }
        commandServer = nil
    }

    override func sleep() async {
        commandServer?.pause()
    }

    override func wake() {
        commandServer?.wake()
    }

    func writeMessage(_ message: String) {
        commandServer?.writeMessage(4, message: message)
        log.info("\(message, privacy: .public)")
    }

    func reloadService() throws {
        guard let server = commandServer,
              let url = Bundle.main.url(forResource: "config", withExtension: "json"),
              let config = try? String(contentsOf: url, encoding: .utf8)
        else { return }
        reasserting = true
        defer { reasserting = false }
        try server.startOrReloadService(config.replacingOccurrences(of: "{BUNDLE}", with: Bundle.main.bundlePath), options: LibboxOverrideOptions())
    }

    func stopService() {
        try? commandServer?.closeService()
        platform.reset()
    }
}

func tunnelError(_ message: String) -> NSError {
    NSError(domain: "VPN43", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

// MARK: - Libbox 平台接口（iOS 部分）

final class PlatformInterface: NSObject, LibboxPlatformInterfaceProtocol, LibboxCommandServerHandlerProtocol {
    private unowned let tunnel: PacketTunnelProvider
    private var networkSettings: NEPacketTunnelNetworkSettings?
    private var nwMonitor: NWPathMonitor?
    private var lastNetworkPath: String?

    init(_ tunnel: PacketTunnelProvider) {
        self.tunnel = tunnel
    }

    func reset() {
        networkSettings = nil
        nwMonitor?.cancel()
        nwMonitor = nil
        lastNetworkPath = nil
    }

    // 建立隧道：把 sing-box 的 TUN 参数翻译成 NEPacketTunnelNetworkSettings
    func openTun(_ options: LibboxTunOptionsProtocol?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        try runBlocking { [self] in
            try await openTun0(options, ret0_)
        }
    }

    private func openTun0(_ options: LibboxTunOptionsProtocol?, _ ret0_: UnsafeMutablePointer<Int32>?) async throws {
        guard let options, let ret0_ else {
            throw tunnelError("openTun 参数为空")
        }
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        let autoRoute = options.getAutoRoute()
        let dnsMode = options.getDNSMode()!.value
        var dnsServers: [String] = []
        if dnsMode != LibboxDNSModeDisabled, autoRoute || !dnsMode.isEmpty {
            let it = try options.getDNSServerAddress()
            while it.hasNext() {
                dnsServers.append(it.next())
            }
        }
        if autoRoute || !dnsServers.isEmpty {
            settings.mtu = NSNumber(value: options.getMTU())
            var dnsSettings: NEDNSSettings?
            if !dnsServers.isEmpty {
                dnsSettings = NEDNSSettings(servers: dnsServers)
            }

            var v4Addr: [String] = []
            var v4Mask: [String] = []
            let a4 = options.getInet4Address()!
            while a4.hasNext() {
                let p = a4.next()!
                v4Addr.append(p.address())
                v4Mask.append(p.mask())
            }
            var v4Routes: [NEIPv4Route] = []
            var v4Exclude: [NEIPv4Route] = []
            let r4 = options.getInet4RouteAddress()!
            if !autoRoute {
                for s in dnsServers where !s.contains(":") {
                    v4Routes.append(NEIPv4Route(destinationAddress: s, subnetMask: "255.255.255.255"))
                }
            } else if r4.hasNext() {
                while r4.hasNext() {
                    let p = r4.next()!
                    v4Routes.append(NEIPv4Route(destinationAddress: p.address(), subnetMask: p.mask()))
                }
            } else {
                v4Routes.append(NEIPv4Route.default())
            }
            let e4 = options.getInet4RouteExcludeAddress()!
            while e4.hasNext() {
                let p = e4.next()!
                v4Exclude.append(NEIPv4Route(destinationAddress: p.address(), subnetMask: p.mask()))
            }
            if !v4Addr.isEmpty {
                let s4 = NEIPv4Settings(addresses: v4Addr, subnetMasks: v4Mask)
                s4.includedRoutes = v4Routes
                s4.excludedRoutes = v4Exclude
                settings.ipv4Settings = s4
            }

            var v6Addr: [String] = []
            var v6Prefix: [NSNumber] = []
            let a6 = options.getInet6Address()!
            while a6.hasNext() {
                let p = a6.next()!
                v6Addr.append(p.address())
                v6Prefix.append(NSNumber(value: p.prefix()))
            }
            var v6Routes: [NEIPv6Route] = []
            var v6Exclude: [NEIPv6Route] = []
            let r6 = options.getInet6RouteAddress()!
            if !autoRoute {
                for s in dnsServers where s.contains(":") {
                    v6Routes.append(NEIPv6Route(destinationAddress: s, networkPrefixLength: 128))
                }
            } else if r6.hasNext() {
                while r6.hasNext() {
                    let p = r6.next()!
                    v6Routes.append(NEIPv6Route(destinationAddress: p.address(), networkPrefixLength: NSNumber(value: p.prefix())))
                }
            } else {
                v6Routes.append(NEIPv6Route.default())
            }
            let e6 = options.getInet6RouteExcludeAddress()!
            while e6.hasNext() {
                let p = e6.next()!
                v6Exclude.append(NEIPv6Route(destinationAddress: p.address(), networkPrefixLength: NSNumber(value: p.prefix())))
            }
            if !v6Addr.isEmpty {
                let s6 = NEIPv6Settings(addresses: v6Addr, networkPrefixLengths: v6Prefix)
                s6.includedRoutes = v6Routes
                s6.excludedRoutes = v6Exclude
                settings.ipv6Settings = s6
            }

            let hasDefault = v4Routes.contains { $0.destinationAddress == "0.0.0.0" && $0.destinationSubnetMask == "0.0.0.0" }
            if !hasDefault {
                dnsSettings?.matchDomains = [""]
                dnsSettings?.matchDomainsNoSearch = true
            }
            settings.dnsSettings = dnsSettings
        }

        if options.isHTTPProxyEnabled() {
            let proxy = NEProxySettings()
            let server = NEProxyServer(address: options.getHTTPProxyServer(), port: Int(options.getHTTPProxyServerPort()))
            proxy.httpServer = server
            proxy.httpsServer = server
            proxy.httpEnabled = true
            proxy.httpsEnabled = true
            var bypass: [String] = []
            let b = options.getHTTPProxyBypassDomain()!
            while b.hasNext() {
                bypass.append(b.next())
            }
            if !bypass.isEmpty {
                proxy.exceptionList = bypass
            }
            var match: [String] = []
            let m = options.getHTTPProxyMatchDomain()!
            while m.hasNext() {
                match.append(m.next())
            }
            if !match.isEmpty {
                proxy.matchDomains = match
            }
            settings.proxySettings = proxy
        }

        networkSettings = settings
        try await tunnel.setTunnelNetworkSettings(settings)

        if let fd = tunnel.packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32 {
            ret0_.pointee = fd
            return
        }
        let fd = LibboxGetTunnelFileDescriptor()
        if fd != -1 {
            ret0_.pointee = fd
        } else {
            throw tunnelError("拿不到隧道文件描述符")
        }
    }

    func usePlatformAutoDetectControl() -> Bool { false }
    func autoDetectControl(_: Int32) throws {}

    func findConnectionOwner(_: Int32, sourceAddress _: String?, sourcePort _: Int32, destinationAddress _: String?, destinationPort _: Int32) throws -> LibboxConnectionOwner {
        throw tunnelError("not implemented")
    }

    func writeLog(_ message: String?) {
        if let message { tunnel.writeMessage(message) }
    }

    // 网络切换监听（Wi-Fi / 蜂窝）
    func startDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        guard let listener else { return }
        let monitor = NWPathMonitor()
        nwMonitor = monitor
        let semaphore = DispatchSemaphore(value: 0)
        monitor.pathUpdateHandler = { path in
            self.onUpdate(listener, path)
            semaphore.signal()
            monitor.pathUpdateHandler = { path in
                self.onUpdate(listener, path)
            }
        }
        monitor.start(queue: DispatchQueue.global())
        semaphore.wait()
    }

    private func onUpdate(_ listener: LibboxInterfaceUpdateListenerProtocol, _ path: Network.NWPath) {
        var parts: [String] = ["\(path.status)"]
        parts.append(path.availableInterfaces.map { "\($0.name)#\($0.index)" }.joined(separator: ","))
        if path.isExpensive { parts.append("expensive") }
        if path.isConstrained { parts.append("constrained") }
        let desc = parts.joined(separator: " ")
        listener.updateNetworkPath(desc)
        if desc == lastNetworkPath { return }
        lastNetworkPath = desc
        guard path.status != .unsatisfied, let iface = path.availableInterfaces.first else {
            listener.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
            return
        }
        listener.updateDefaultInterface(iface.name, interfaceIndex: Int32(iface.index), isExpensive: path.isExpensive, isConstrained: path.isConstrained)
    }

    func closeDefaultInterfaceMonitor(_: LibboxInterfaceUpdateListenerProtocol?) throws {
        nwMonitor?.cancel()
        nwMonitor = nil
        lastNetworkPath = nil
    }

    func getInterfaces() throws -> LibboxNetworkInterfaceIteratorProtocol {
        guard let nwMonitor else { throw tunnelError("NWMonitor not started") }
        let path = nwMonitor.currentPath
        if path.status == .unsatisfied { return InterfaceArray([]) }
        var list: [LibboxNetworkInterface] = []
        for it in path.availableInterfaces {
            let i = LibboxNetworkInterface()
            i.name = it.name
            i.index = Int32(it.index)
            switch it.type {
            case .wifi: i.type = LibboxInterfaceTypeWIFI
            case .cellular: i.type = LibboxInterfaceTypeCellular
            case .wiredEthernet: i.type = LibboxInterfaceTypeEthernet
            default: i.type = LibboxInterfaceTypeOther
            }
            list.append(i)
        }
        return InterfaceArray(list)
    }

    final class InterfaceArray: NSObject, LibboxNetworkInterfaceIteratorProtocol {
        private var iterator: IndexingIterator<[LibboxNetworkInterface]>
        private var nextValue: LibboxNetworkInterface?
        init(_ array: [LibboxNetworkInterface]) { iterator = array.makeIterator() }
        func hasNext() -> Bool {
            nextValue = iterator.next()
            return nextValue != nil
        }
        func next() -> LibboxNetworkInterface? { nextValue }
    }

    func underNetworkExtension() -> Bool { true }
    func includeAllNetworks() -> Bool { false }

    func clearDNSCache() {
        guard let networkSettings else { return }
        runBlocking {
            self.tunnel.reasserting = true
            defer { self.tunnel.reasserting = false }
            await withCheckedContinuation { c in self.tunnel.setTunnelNetworkSettings(nil) { _ in c.resume() } }
            await withCheckedContinuation { c in self.tunnel.setTunnelNetworkSettings(networkSettings) { _ in c.resume() } }
        }
    }

    func readWIFIState() -> LibboxWIFIState? { nil }
    func readWIFISSID() -> String? { nil }

    func connectSSHAgent(_: UnsafeMutablePointer<Int32>?) throws {
        throw tunnelError("not supported")
    }

    func serviceStop() throws { tunnel.stopService() }

    func serviceReload() throws { try tunnel.reloadService() }

    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        let status = LibboxSystemProxyStatus()
        if let proxy = networkSettings?.proxySettings, proxy.httpServer != nil {
            status.available = true
            status.enabled = proxy.httpEnabled
        }
        return status
    }

    func setSystemProxyEnabled(_: Bool) throws {}
    func triggerNativeCrash() throws {}
    func writeDebugMessage(_ message: String?) {
        if let message { log.debug("\(message, privacy: .public)") }
    }

    func send(_: LibboxNotification?) throws {}
    func cancelNotification(_: String?, typeID _: Int32) throws {}
    func startNeighborMonitor(_: LibboxNeighborUpdateListenerProtocol?) throws {}
    func closeNeighborMonitor(_: LibboxNeighborUpdateListenerProtocol?) throws {}
    func registerMyInterface(_: String?) {}
    func localDNSTransport() -> (any LibboxLocalDNSTransportProtocol)? { nil }
    func systemCertificates() -> (any LibboxStringIteratorProtocol)? { nil }
    func usePlatformShell() -> Bool { false }
    func checkPlatformShell() throws { throw tunnelError("not supported") }
    func openShellSession(_: LibboxPlatformUser?, command _: String?, environ _: (any LibboxStringIteratorProtocol)?, term _: String?, rows _: Int32, cols _: Int32) throws -> any LibboxShellSessionProtocol {
        throw tunnelError("not supported")
    }

    func readSystemSSHHostKey(_ error: NSErrorPointer) -> String {
        error?.pointee = tunnelError("not supported")
        return ""
    }

    func lookupSFTPServer(_ error: NSErrorPointer) -> String {
        error?.pointee = tunnelError("not supported")
        return ""
    }

    func tailscaleHostname() -> String { "iPhone" }
    func usePlatformBridge() -> Bool { false }
    func createBridge(_: LibboxBridgeOptions?) throws -> any LibboxBridgeSessionProtocol {
        throw tunnelError("not supported")
    }

    func lookupUser(_: String?) throws -> LibboxPlatformUser {
        throw tunnelError("not supported")
    }
}

// MARK: - 同步等待 async（Libbox 回调是同步的）

func runBlocking<T>(_ block: @escaping () async -> T) -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task.detached(priority: .userInitiated) {
        box.value = await block()
        semaphore.signal()
    }
    semaphore.wait()
    return box.value
}

func runBlocking<T>(_ block: @escaping () async throws -> T) throws -> T {
    let semaphore = DispatchSemaphore(value: 0)
    let box = ResultBox<T>()
    Task.detached(priority: .userInitiated) {
        do {
            box.result = .success(try await block())
        } catch {
            box.result = .failure(error)
        }
        semaphore.signal()
    }
    semaphore.wait()
    return try box.result.get()
}

private final class ResultBox<T> {
    var result: Result<T, Error>!
    var value: T!
}
