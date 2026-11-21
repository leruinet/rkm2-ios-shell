// PumpViz 企业门户 iOS 外壳：一个原生窗口，里面只放门户网页（WKWebView）。
// 只编一次（GitHub Actions 的 macOS 上 swiftc 直接编，不用 Xcode 工程），所有企业共用这个可执行文件；
// 名称、Bundle ID、版本、图标、门户地址、屏幕方向、是否用电脑版布局，都是服务器出包时换的（Info.plist + portal.json）。
// 出的是未签名 .ipa，企业用自己的苹果证书重签名后安装 / 分发。
import UIKit
import WebKit

@main
final class AppDelegate: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        return true
    }
}

// 场景生命周期；Info.plist 的 UISceneDelegateClassName 按 "SceneDelegate" 这个名字找
@objc(SceneDelegate)
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard let ws = scene as? UIWindowScene else { return }
        let w = UIWindow(windowScene: ws)
        w.rootViewController = WebViewController()
        w.makeKeyAndVisible()
        window = w
    }
}

// MARK: - Config (portal.json in the app bundle)

struct PortalConfig: Decodable {
    let url: String
    let name: String?
    let hosts: [String]?
    let color: String?
    let orientation: String?   // auto（跟随手机）/ landscape（强制横屏）/ portrait（强制竖屏）
    let desktop: Bool?         // 横屏用电脑版布局：UA 带 PvLayout/desktop，前端把视口设为 1280 宽再缩放显示

    static func load() throws -> PortalConfig {
        guard let fileURL = Bundle.main.url(forResource: "portal", withExtension: "json") else {
            throw NSError(domain: "PortalApp", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "portal.json not found in app bundle"])
        }
        var data = try Data(contentsOf: fileURL)
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { data.removeFirst(3) } // strip UTF-8 BOM
        return try JSONDecoder().decode(PortalConfig.self, from: data)
    }

    var startURL: URL? { URL(string: url) }

    var orientationMask: UIInterfaceOrientationMask {
        switch (orientation ?? "auto").lowercased() {
        case "landscape": return .landscape
        case "portrait": return UIDevice.current.userInterfaceIdiom == .pad ? [.portrait, .portraitUpsideDown] : .portrait
        default: return UIDevice.current.userInterfaceIdiom == .pad ? .all : .allButUpsideDown
        }
    }

    /// Hosts that stay inside the app: the start-page host + "hosts" (supports "*.example.com").
    var allowedHosts: [String] {
        var list = (hosts ?? []).map { $0.lowercased() }
        if let h = startURL?.host?.lowercased() { list.append(h) }
        return list
    }

    func isInApp(_ url: URL?) -> Bool {
        guard let url = url, let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else { return false }
        for h in allowedHosts {
            if h == host { return true }
            if h.hasPrefix("*."), host.hasSuffix(String(h.dropFirst(1))) { return true }
        }
        return false
    }

    var uiColor: UIColor {
        guard var s = color?.trimmingCharacters(in: .whitespaces), !s.isEmpty else { return UIColor(red: 0.082, green: 0.396, blue: 0.753, alpha: 1) }
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return UIColor(red: 0.082, green: 0.396, blue: 0.753, alpha: 1) }
        return UIColor(red: CGFloat((v >> 16) & 0xFF) / 255,
                       green: CGFloat((v >> 8) & 0xFF) / 255,
                       blue: CGFloat(v & 0xFF) / 255, alpha: 1)
    }
}

/// Avoids the WKUserContentController -> handler retain cycle.
private final class WeakScriptHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(ucc, didReceive: message)
    }
}

private func isChinese() -> Bool {
    return (Locale.preferredLanguages.first ?? "").hasPrefix("zh")
}

// MARK: - WebViewController

final class WebViewController: UIViewController {

    private var config: PortalConfig?
    private var webView: WKWebView!
    private let progress = UIProgressView(progressViewStyle: .bar)
    private let splash = UILabel()
    private let errorBox = UIView()
    private let errorLabel = UILabel()
    private var progressObservation: NSKeyValueObservation?
    private var lastFailedURL: URL?
    private var downloadDestination: URL?

    private static let userAgentSuffix = "Mobile/15E148 PvPortalApp/1 (ios)"

    // 屏幕方向按 portal.json（Info.plist 里服务器也按同一选项写了支持的方向）
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask { config?.orientationMask ?? .allButUpsideDown }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        config?.orientation?.lowercased() == "landscape" ? .landscapeRight : .portrait
    }
    override var shouldAutorotate: Bool { true }

    // MARK: lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        do {
            config = try PortalConfig.load()
        } catch {
            view.backgroundColor = .systemBackground
            showFatal("portal.json: \(error.localizedDescription)")
            return
        }
        guard let cfg = config, let start = cfg.startURL else {
            view.backgroundColor = .systemBackground
            showFatal("portal.json: invalid url")
            return
        }
        view.backgroundColor = cfg.uiColor
        if #available(iOS 16.0, *) { setNeedsUpdateOfSupportedInterfaceOrientations() }   // 配置读到后按门户选项限定方向
        buildWebView()
        buildOverlays(cfg)
        webView.load(URLRequest(url: start))
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        guard let c = config?.uiColor else { return .default }
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: &a)
        let lum = 0.299 * r + 0.587 * g + 0.114 * b
        return lum > 0.75 ? .darkContent : .lightContent
    }

    deinit {
        progressObservation?.invalidate()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "pvapp")
    }

    // MARK: UI

    private func buildWebView() {
        let conf = WKWebViewConfiguration()
        conf.websiteDataStore = WKWebsiteDataStore.default()          // persistent cookies / localStorage
        conf.applicationNameForUserAgent = Self.userAgentSuffix + (config?.desktop == true ? " PvLayout/desktop" : "")
        conf.allowsInlineMediaPlayback = true

        let ucc = WKUserContentController()
        ucc.add(WeakScriptHandler(self), name: "pvapp")
        // Same JS API as the Android shell: window.PvAppNative.saveFile / print / platform
        let js = """
        window.PvAppNative = {
          platform: function () { return 'ios'; },
          saveFile: function (name, b64, mime) {
            window.webkit.messageHandlers.pvapp.postMessage({cmd: 'save', name: name, b64: b64, mime: mime});
            return true;
          },
          print: function () { window.webkit.messageHandlers.pvapp.postMessage({cmd: 'print'}); }
        };
        """
        ucc.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        conf.userContentController = ucc

        let wv = WKWebView(frame: .zero, configuration: conf)
        wv.translatesAutoresizingMaskIntoConstraints = false
        wv.allowsBackForwardNavigationGestures = true
        wv.navigationDelegate = self
        wv.uiDelegate = self
        if #available(iOS 16.4, *) { wv.isInspectable = false }
        view.addSubview(wv)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wv.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        webView = wv
    }

    private func buildOverlays(_ cfg: PortalConfig) {
        // progress bar
        progress.translatesAutoresizingMaskIntoConstraints = false
        progress.progressTintColor = cfg.uiColor
        progress.trackTintColor = .clear
        view.addSubview(progress)
        NSLayoutConstraint.activate([
            progress.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progress.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progress.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
            guard let self = self else { return }
            self.progress.isHidden = false
            self.progress.setProgress(Float(wv.estimatedProgress), animated: true)
            if wv.estimatedProgress >= 1 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { self.progress.isHidden = true }
            }
        }

        // splash (shown until the first page commits)
        splash.translatesAutoresizingMaskIntoConstraints = false
        splash.text = cfg.name
        splash.textAlignment = .center
        splash.font = .boldSystemFont(ofSize: 24)
        splash.textColor = preferredStatusBarStyle == .darkContent ? .darkGray : .white
        splash.backgroundColor = cfg.uiColor
        view.addSubview(splash)
        pin(splash)

        // error screen
        errorBox.translatesAutoresizingMaskIntoConstraints = false
        errorBox.backgroundColor = .systemBackground
        errorBox.isHidden = true
        view.addSubview(errorBox)
        pin(errorBox)

        let title = UILabel()
        title.text = isChinese() ? "无法连接到服务器" : "Unable to connect"
        title.font = .boldSystemFont(ofSize: 20)
        title.textAlignment = .center
        errorLabel.font = .systemFont(ofSize: 14)
        errorLabel.textColor = .secondaryLabel
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 0
        let retry = UIButton(type: .system)
        retry.setTitle(isChinese() ? "重试" : "Retry", for: .normal)
        retry.titleLabel?.font = .boldSystemFont(ofSize: 17)
        retry.addTarget(self, action: #selector(retryTapped), for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [title, errorLabel, retry])
        stack.axis = .vertical
        stack.spacing = 16
        stack.alignment = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        errorBox.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerYAnchor.constraint(equalTo: errorBox.centerYAnchor),
            stack.leadingAnchor.constraint(equalTo: errorBox.leadingAnchor, constant: 32),
            stack.trailingAnchor.constraint(equalTo: errorBox.trailingAnchor, constant: -32),
        ])
    }

    private func pin(_ v: UIView) {
        NSLayoutConstraint.activate([
            v.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            v.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            v.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            v.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func showFatal(_ text: String) {
        let l = UILabel()
        l.text = text
        l.numberOfLines = 0
        l.textAlignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(l)
        NSLayoutConstraint.activate([
            l.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            l.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            l.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])
    }

    private func showError(_ error: Error, url: URL?) {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if ns.domain == "WebKitErrorDomain" && ns.code == 102 { return } // "Frame load interrupted" (downloads)
        lastFailedURL = url ?? webView.url ?? config?.startURL
        errorLabel.text = ns.localizedDescription
        errorBox.isHidden = false
        splash.isHidden = true
        progress.isHidden = true
    }

    @objc private func retryTapped() {
        errorBox.isHidden = true
        if let u = lastFailedURL ?? config?.startURL {
            webView.load(URLRequest(url: u))
        } else {
            webView.reload()
        }
    }

    // MARK: JS bridge actions

    private func trusted(_ message: WKScriptMessage) -> Bool {
        guard message.frameInfo.isMainFrame, let cfg = config else { return false }
        return cfg.isInApp(message.frameInfo.request.url) || cfg.isInApp(webView.url)
    }

    private func saveFile(name rawName: String, base64 rawB64: String, mime: String?) {
        var b64 = rawB64
        if b64.hasPrefix("data:"), let comma = b64.firstIndex(of: ",") {
            b64 = String(b64[b64.index(after: comma)...])
        }
        guard let data = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
            toast(isChinese() ? "保存失败：数据无效" : "Save failed: invalid data")
            return
        }
        let name = Self.sanitize(rawName)
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(name)
            try data.write(to: file, options: .atomic)
            share(file, cleanup: dir)
        } catch {
            toast((isChinese() ? "保存失败：" : "Save failed: ") + error.localizedDescription)
        }
    }

    private static func sanitize(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        var s = name.components(separatedBy: bad).joined(separator: "_").trimmingCharacters(in: .whitespaces)
        if s.isEmpty || s == "." || s == ".." { s = "download" }
        if s.count > 120 { s = String(s.prefix(120)) }
        return s
    }

    /// Presents the share sheet (AirDrop, "Save to Files", Open in...).
    private func share(_ file: URL, cleanup dir: URL?) {
        let vc = UIActivityViewController(activityItems: [file], applicationActivities: nil)
        vc.completionWithItemsHandler = { _, _, _, _ in
            if let dir = dir { try? FileManager.default.removeItem(at: dir) }
        }
        if let pop = vc.popoverPresentationController {            // iPad
            pop.sourceView = view
            pop.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            pop.permittedArrowDirections = []
        }
        presentTop(vc)
    }

    private func printPage() {
        let pc = UIPrintInteractionController.shared
        let info = UIPrintInfo(dictionary: nil)
        info.outputType = .general
        info.jobName = config?.name ?? "Document"
        pc.printInfo = info
        pc.printFormatter = webView.viewPrintFormatter()
        pc.present(animated: true, completionHandler: nil)
    }

    private func presentTop(_ vc: UIViewController) {
        var top: UIViewController = self
        while let p = top.presentedViewController { top = p }
        top.present(vc, animated: true)
    }

    private func toast(_ text: String) {
        let a = UIAlertController(title: nil, message: text, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default))
        presentTop(a)
    }

    private func openExternal(_ url: URL) {
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }
}

// MARK: - WKScriptMessageHandler

extension WebViewController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "pvapp", trusted(message),
              let body = message.body as? [String: Any],
              let cmd = body["cmd"] as? String else { return }
        switch cmd {
        case "save":
            guard let b64 = body["b64"] as? String else { return }
            saveFile(name: (body["name"] as? String) ?? "download", base64: b64, mime: body["mime"] as? String)
        case "print":
            printPage()
        default:
            break
        }
    }
}

// MARK: - WKNavigationDelegate

extension WebViewController: WKNavigationDelegate {

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let cfg = config, let url = navigationAction.request.url else { decisionHandler(.cancel); return }

        if #available(iOS 14.5, *), navigationAction.shouldPerformDownload {
            decisionHandler(.download)          // <a download>, blob: downloads
            return
        }

        let scheme = url.scheme?.lowercased() ?? ""
        switch scheme {
        case "http", "https":
            if cfg.isInApp(url) {
                if navigationAction.targetFrame == nil {
                    // target=_blank / window.open to an in-app host: reuse this web view (back gesture returns)
                    webView.load(navigationAction.request)
                    decisionHandler(.cancel)
                } else {
                    decisionHandler(.allow)
                }
            } else if let frame = navigationAction.targetFrame, !frame.isMainFrame {
                decisionHandler(.allow)         // embedded third-party iframes keep working
            } else {
                openExternal(url)               // external hosts: system browser
                decisionHandler(.cancel)
            }
        case "about", "blob":
            decisionHandler(.allow)
        case "tel", "mailto", "sms":
            openExternal(url)
            decisionHandler(.cancel)
        default:
            decisionHandler(.cancel)
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if #available(iOS 14.5, *) {
            let disposition = (navigationResponse.response as? HTTPURLResponse)?
                .value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
            if navigationResponse.isForMainFrame &&
                (!navigationResponse.canShowMIMEType || disposition.hasPrefix("attachment")) {
                decisionHandler(.download)
                return
            }
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        splash.isHidden = true
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        splash.isHidden = true
        errorBox.isHidden = true
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        showError(error, url: webView.url)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        showError(error, url: webView.url)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }

    @available(iOS 14.5, *)
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    @available(iOS 14.5, *)
    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }
}

// MARK: - WKDownloadDelegate (iOS 14.5+)

@available(iOS 14.5, *)
extension WebViewController: WKDownloadDelegate {

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let dest = dir.appendingPathComponent(Self.sanitize(suggestedFilename))
            downloadDestination = dest
            completionHandler(dest)
        } catch {
            completionHandler(nil)
        }
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let dest = downloadDestination else { return }
        downloadDestination = nil
        share(dest, cleanup: dest.deletingLastPathComponent())
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        downloadDestination = nil
        toast((isChinese() ? "下载失败：" : "Download failed: ") + error.localizedDescription)
    }
}

// MARK: - WKUIDelegate

extension WebViewController: WKUIDelegate {

    /// window.open(...) / target=_blank when WebKit asks for a new web view.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = navigationAction.request.url {
            if config?.isInApp(url) == true {
                webView.load(navigationAction.request)
            } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                openExternal(url)
            }
        }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler() })
        presentTop(a)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: isChinese() ? "取消" : "Cancel", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "OK", style: .default) { _ in completionHandler(true) })
        presentTop(a)
    }
}
