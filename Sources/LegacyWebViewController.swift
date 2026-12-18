import UIKit
import WebKit

// Terminal, file and mail readers retain WebKit, with no composer or message handler.
@MainActor final class LegacyWebViewController: UIViewController, WKNavigationDelegate {
    static let readFailure = "読み込めませんでした"
    let url: URL
    private var guarded = false
    private var lastRetry = 0
    private var stopped = false
    private let load: (WKWebView, URLRequest) -> Void
    let onLoad: (Bool, String?) -> Void
    // The bar above this reader, told how the page scrolls.
    let chrome: ReaderChrome?
    private(set) var webView: WKWebView!
    init(url: URL, chrome: ReaderChrome? = nil,
         load: @escaping (WKWebView, URLRequest) -> Void = { view, request in view.load(request) },
         onLoad: @escaping (Bool, String?) -> Void) {
        self.load = load
        self.url = url; self.chrome = chrome; self.onLoad = onLoad
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = TalkLaunch.dryRun ? .nonPersistent() : .default()
        let content = configuration.userContentController
        // The bar above hears the page's own scrolling; nothing else is bridged.
        chrome?.listen(to: configuration)
        do {
            content.addUserScript(WKUserScript(source: try WebReaderPolicy.script(),
                                              injectionTime: .atDocumentStart, forMainFrameOnly: false))
        } catch { onLoad(false, "読み取り専用ガードを読み込めませんでした。"); return }
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.translatesAutoresizingMaskIntoConstraints = false
        webView.accessibilityIdentifier = "web.reader"
        view.addSubview(webView)
        chrome?.follow(webView.scrollView, in: webView)
        NSLayoutConstraint.activate([
            webView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            webView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor)
        ])
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "PocketWebReaderGuard", encodedContentRuleList: WebReaderPolicy.contentRules) { [weak self] list, error in
                Task { @MainActor in
                    guard let self, !self.stopped else { return }
                    guard let list, error == nil else { self.onLoad(false, "通信ガードを準備できませんでした。"); return }
                    content.add(list); self.guarded = true
                    self.loadOriginal()
                }
            }
    }
    private func loadOriginal() {
        guard guarded, !stopped else { return }
        load(webView, PocketDevice.request(URLRequest(url: url)))
    }
    func retry(_ attempt: Int) {
        guard attempt > lastRetry, guarded, !stopped else { return }
        lastRetry = attempt
        loadOriginal()
    }
    func shutdown() { stopped = true; webView?.navigationDelegate = nil; webView?.stopLoading(); chrome?.stop() }
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        decisionHandler((action.request.httpMethod ?? "GET").uppercased() == "GET" ? .allow : .cancel)
    }
    private func failed(_ error: Error) {
        guard !stopped, (error as? URLError)?.code != .cancelled else { return }
        onLoad(false, Self.readFailure)
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { onLoad(false, nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError failure: Error) { failed(failure) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError failure: Error) { failed(failure) }
}
