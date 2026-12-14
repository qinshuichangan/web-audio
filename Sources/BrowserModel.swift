import Foundation
import WebKit

struct FoundMedia: Identifiable {
    let id = UUID()
    let url: String
    let how: String
    var mime: String
    let page: String
    let frame: WKFrameInfo?
    let mainPage: String      // 发现它时，地址栏里的页面
    var title: String         // 那个页面的标题（用来给文件命名）

    var isBlob: Bool { url.hasPrefix("blob:") }

    var displayName: String {
        if isBlob { return "页面内音频（blob）" }
        if let u = URL(string: url) {
            let last = u.lastPathComponent.removingPercentEncoding ?? u.lastPathComponent
            if !last.isEmpty && last != "/" { return last }
            return u.host ?? url
        }
        return url
    }

    var host: String {
        if isBlob { return URL(string: String(url.dropFirst(5)))?.host ?? "blob" }
        return URL(string: url)?.host ?? ""
    }

    var tag: String {
        let src: String
        switch how {
        case "audio": src = "<audio>"
        case "video": src = "<video>"
        case "source": src = "<source>"
        case "fetch", "xhr": src = "网络请求"
        case "link": src = "链接"
        case "resource": src = "已加载资源"
        case "blob": src = "blob"
        case "page": src = "直接打开"
        default: src = how
        }
        return mime.isEmpty ? src : "\(src) · \(mime)"
    }
}

@MainActor
final class BrowserModel: NSObject, ObservableObject {
    @Published var found: [FoundMedia] = []
    @Published var address = ""
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var isLoading = false
    @Published var progress: Double = 0
    var editingAddress = false
    /// 发现新音频时调用（自动下载用）
    var onFound: ((FoundMedia) -> Void)?

    let webView: WKWebView
    private var observers: [NSKeyValueObservation] = []
    private static let lastURLKey = "lastURL"
    private static let visitedKey = "visitedLinks"
    /// 点过并打开了的链接（页面路径|链接文字）
    private var visited: Set<String> = Set(UserDefaults.standard.stringArray(forKey: BrowserModel.visitedKey) ?? [])
    private var pendingClick: (key: String, page: String, time: Date)?

    override init() {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.applicationNameForUserAgent = "Version/18.0 Mobile/15E148 Safari/604.1"
        let ucc = WKUserContentController()
        config.userContentController = ucc
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()

        ucc.add(MessageRelay(self), contentWorld: .page, name: "wa")
        installScripts()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true

        observers = [
            webView.observe(\.title, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.titleChanged(wv) }
            },
            webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.urlChanged(wv.url) }
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.canGoBack = wv.canGoBack }
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.canGoForward = wv.canGoForward }
            },
            webView.observe(\.isLoading, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.isLoading = wv.isLoading }
            },
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                Task { @MainActor in self?.progress = wv.estimatedProgress }
            },
        ]

        if let last = UserDefaults.standard.string(forKey: Self.lastURLKey), let u = URL(string: last) {
            address = last
            webView.load(URLRequest(url: u))
        }
    }

    func go(_ text: String) {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        if !t.lowercased().hasPrefix("http://") && !t.lowercased().hasPrefix("https://") {
            t = "https://" + t
        }
        guard let u = URL(string: t) else { return }
        webView.load(URLRequest(url: u))
    }

    func reloadOrStop() {
        if webView.isLoading { webView.stopLoading() } else { webView.reload() }
    }

    private var marksJSON: String {
        let data = (try? JSONSerialization.data(withJSONObject: Array(visited))) ?? Data("[]".utf8)
        return String(data: data, encoding: .utf8) ?? "[]"
    }

    /// 标记数据放在注入脚本的最前面，新打开的页面一开始就有
    private func installScripts() {
        let ucc = webView.configuration.userContentController
        ucc.removeAllUserScripts()
        ucc.addUserScript(WKUserScript(source: "window.__waMarks = \(marksJSON);",
                                       injectionTime: .atDocumentStart, forMainFrameOnly: true))
        ucc.addUserScript(WKUserScript(source: snifferJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
    }

    /// 已经打开着的页面（比如按返回回来的）也更新标记
    func pushMarks() {
        webView.evaluateJavaScript("window.__waSetMarks && window.__waSetMarks(\(marksJSON)); 0", completionHandler: nil)
    }

    private func urlChanged(_ u: URL?) {
        guard let u else { return }
        // 点了链接后 5 秒内跳到了别的页面，就算「点过」
        if let p = pendingClick, Date().timeIntervalSince(p.time) < 5, u.absoluteString != p.page {
            pendingClick = nil
            if !visited.contains(p.key) {
                visited.insert(p.key)
                UserDefaults.standard.set(Array(visited), forKey: Self.visitedKey)
                installScripts()
            }
        }
        pushMarks()
        if !editingAddress { address = u.absoluteString }
        if u.scheme == "http" || u.scheme == "https" {
            UserDefaults.standard.set(u.absoluteString, forKey: Self.lastURLKey)
        }
    }

    func receive(_ m: WKScriptMessage) {
        guard let d = m.body as? [String: Any] else { return }
        if d["type"] as? String == "click" {
            if let key = d["key"] as? String, let page = d["page"] as? String {
                pendingClick = (key, page, Date())
            }
            return
        }
        guard let url = d["url"] as? String else { return }
        add(url: url,
            how: d["how"] as? String ?? "",
            mime: d["mime"] as? String ?? "",
            page: d["page"] as? String ?? "",
            frame: m.frameInfo)
    }

    func add(url: String, how: String, mime: String, page: String, frame: WKFrameInfo?) {
        if let i = found.firstIndex(where: { $0.url == url }) {
            if found[i].mime.isEmpty && !mime.isEmpty { found[i].mime = mime }
            return
        }
        found.insert(FoundMedia(url: url, how: how, mime: mime, page: page, frame: frame,
                                mainPage: webView.url?.absoluteString ?? page,
                                title: webView.title ?? ""), at: 0)
        onFound?(found[0])
    }

    /// 下载完成时用的标题（发现时标题可能还没出来）
    func titleFor(_ url: String) -> String {
        guard let it = found.first(where: { $0.url == url }) else { return "" }
        if !it.title.isEmpty { return it.title }
        if webView.url?.absoluteString == it.mainPage { return webView.title ?? "" }
        return ""
    }

    /// 还停在那个页面上的话，返回上一页
    func goBack(from page: String) {
        if webView.url?.absoluteString == page, webView.canGoBack { webView.goBack() }
    }

    // 页面标题晚一点才出来时，补给这个页面上已经发现的音频
    private func titleChanged(_ wv: WKWebView) {
        guard let t = wv.title, !t.isEmpty, let cur = wv.url?.absoluteString else { return }
        for i in found.indices where found[i].title.isEmpty && found[i].mainPage == cur {
            found[i].title = t
        }
    }
}

extension BrowserModel: WKNavigationDelegate, WKUIDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let r = navigationResponse.response
        if let m = r.mimeType?.lowercased(), m.hasPrefix("audio/") || m.contains("mpegurl"), let u = r.url {
            add(url: u.absoluteString, how: "page", mime: m, page: webView.url?.absoluteString ?? "", frame: nil)
            if !navigationResponse.canShowMIMEType { return .cancel }
        }
        return .allow
    }

    // target="_blank" 的链接在当前页打开
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pushMarks()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        webView.reload()
    }
}

/// 避免 WKUserContentController 强引用 BrowserModel
@MainActor
final class MessageRelay: NSObject, WKScriptMessageHandler {
    weak var target: BrowserModel?
    init(_ t: BrowserModel) { target = t }
    func userContentController(_ c: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.receive(message)
    }
}
