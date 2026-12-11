import Combine
import Foundation
import LightBrowserCore
import WebKit

/// One tab: a WKWebView plus the bits of its state the UI shows.
@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let id = UUID()
    let webView: WKWebView
    @Published var title: String = "New Tab"
    @Published var url: URL?
    @Published var addressText: String = ""
    @Published var isLoading = false
    @Published var progress: Double = 0
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var lastError: String?

    /// Opens a page in a new tab (target=_blank, window.open).
    var openInNewTab: ((WKWebViewConfiguration) -> WKWebView?)?
    var onClose: (() -> Void)?

    private var observations: [NSKeyValueObservation] = []

    init(configuration: WKWebViewConfiguration) {
        webView = WKWebView(frame: .zero, configuration: configuration)
        super.init()
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.navigationDelegate = self
        webView.uiDelegate = self
        observe()
    }

    private func observe() {
        func watch<Value>(_ keyPath: KeyPath<WKWebView, Value>) -> NSKeyValueObservation {
            webView.observe(keyPath, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.sync() }
            }
        }
        observations = [
            watch(\.title), watch(\.url), watch(\.isLoading),
            watch(\.estimatedProgress), watch(\.canGoBack), watch(\.canGoForward)
        ]
    }

    private func sync() {
        let newTitle = webView.title ?? ""
        title = newTitle.isEmpty ? (webView.url?.host ?? "New Tab") : newTitle
        if url != webView.url {
            url = webView.url
            addressText = webView.url?.absoluteString ?? addressText
        }
        isLoading = webView.isLoading
        progress = webView.estimatedProgress
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }

    func load(_ input: String) {
        guard let resolution = URLInputParser.resolve(input) else { return }
        load(resolution.url)
    }

    func load(_ url: URL) {
        lastError = nil
        addressText = url.absoluteString
        if url.isFileURL {
            webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    func tearDown() {
        observations.forEach { $0.invalidate() }
        observations = []
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        lastError = nil
    }

    private func report(_ error: Error) {
        let nsError = error as NSError
        // Cancelled navigations (e.g. typing a new URL mid-load) are not errors.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return } // frame load interrupted
        lastError = nsError.localizedDescription
    }

    // MARK: WKUIDelegate

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        openInNewTab?(configuration)
    }

    func webViewDidClose(_ webView: WKWebView) {
        onClose?()
    }
}

/// All tabs plus the shared, ephemeral website data store.
@MainActor
final class BrowserModel: ObservableObject {
    static let homeURL = URL(string: "https://duckduckgo.com/")!

    @Published private(set) var tabs: [BrowserTab] = []
    @Published var selectedTabID: UUID?
    /// Bumped to ask the address bar to take focus (⌘L, new tab).
    @Published var focusAddressBarRequest = 0
    @Published var showingProxySettings = false

    let proxy: ProxyController
    private(set) var dataStore: WKWebsiteDataStore
    private var cancellables: Set<AnyCancellable> = []
    private var tabCancellables: [UUID: AnyCancellable] = [:]

    init(proxy: ProxyController) {
        self.proxy = proxy
        dataStore = BrowserModel.makeDataStore()
        proxy.attach(dataStore)

        // Re-render when the proxy configuration changes (route pill).
        proxy.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        let first = newTab(url: nil, select: true)
        // Wait for the local engine before the first load so nothing races past it.
        if proxy.localPort != nil || proxy.settings.mode == .direct {
            first.load(BrowserModel.homeURL)
        } else {
            proxy.$localPort.compactMap { $0 }.first()
                .sink { [weak first] _ in first?.load(BrowserModel.homeURL) }
                .store(in: &cancellables)
        }
    }

    /// Non-persistent: cookies, cache and local storage live in memory only.
    static func makeDataStore() -> WKWebsiteDataStore {
        WKWebsiteDataStore.nonPersistent()
    }

    var selectedTab: BrowserTab? {
        tabs.first { $0.id == selectedTabID } ?? tabs.first
    }

    private func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.preferences.isFraudulentWebsiteWarningEnabled = true
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true
        return configuration
    }

    @discardableResult
    func newTab(url: URL? = nil, select: Bool = true, configuration: WKWebViewConfiguration? = nil) -> BrowserTab {
        // WebKit-supplied configurations (window.open) already share this tab's data store.
        let config = configuration ?? makeConfiguration()
        let tab = BrowserTab(configuration: config)
        tab.openInNewTab = { [weak self] configuration in
            self?.newTab(select: true, configuration: configuration).webView
        }
        tab.onClose = { [weak self, weak tab] in
            guard let self, let tab else { return }
            self.close(tab.id)
        }
        tabCancellables[tab.id] = tab.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        tabs.append(tab)
        if select { selectedTabID = tab.id }
        if let url {
            tab.load(url)
        } else if configuration == nil {
            focusAddressBarRequest += 1
        }
        return tab
    }

    func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs.remove(at: index)
        tab.tearDown()
        tabCancellables[id] = nil
        if tabs.isEmpty {
            newTab()
        } else if selectedTabID == id {
            selectedTabID = tabs[min(index, tabs.count - 1)].id
        }
    }

    func closeSelectedTab() {
        if let id = selectedTab?.id { close(id) }
    }

    func select(offset: Int) {
        guard let current = selectedTab, let index = tabs.firstIndex(where: { $0.id == current.id }), !tabs.isEmpty else { return }
        let next = (index + offset + tabs.count) % tabs.count
        selectedTabID = tabs[next].id
    }

    /// Wipes every cookie, cache entry and storage item, then starts over with a fresh store and one tab.
    func burnSession() {
        let old = dataStore
        for tab in tabs { tab.tearDown() }
        tabs.removeAll()
        tabCancellables.removeAll()
        old.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) {}
        proxy.detach(old)

        dataStore = BrowserModel.makeDataStore()
        proxy.attach(dataStore)
        newTab(url: BrowserModel.homeURL, select: true)
    }

    func routeResolution(for tab: BrowserTab?) -> RouteResolution {
        proxy.resolution(for: tab?.url?.host)
    }
}
