import LightBrowserCore
import Network
import WebKit
import XCTest

/// Loads real pages in a WKWebView whose data store points at the embedded proxy engine.
/// Needs network access; run on macOS.
@MainActor
final class WebKitProxyTests: XCTestCase {
    final class Loader: NSObject, WKNavigationDelegate {
        var continuation: CheckedContinuation<Void, Error>?
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            continuation?.resume(); continuation = nil
        }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            continuation?.resume(throwing: error); continuation = nil
        }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            continuation?.resume(throwing: error); continuation = nil
        }
    }

    final class TunnelLog: @unchecked Sendable {
        private let lock = NSLock()
        private var hosts: [String] = []
        func add(_ h: String) { lock.lock(); hosts.append(h); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return hosts }
    }

    private var server: LocalProxyServer?
    private let log = TunnelLog()

    override func tearDown() async throws {
        server?.stop()
        server = nil
    }

    private func startEngine(_ settings: ProxySettings = ProxySettings(mode: .direct)) async throws -> UInt16 {
        let s = LocalProxyServer(runtime: ProxyRuntime(settings: settings))
        let log = self.log
        s.onTunnel = { target, _ in log.add(target.host) }
        server = s
        return try await s.start(port: 0)
    }

    private func config(port: UInt16) -> ProxyConfiguration {
        ProxyConfiguration(httpCONNECTProxy: .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!))
    }

    private func load(_ url: String, store: WKWebsiteDataStore, timeout: TimeInterval = 30) async throws -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = store
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
        let loader = Loader()
        webView.navigationDelegate = loader
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            loader.continuation = cont
            webView.load(URLRequest(url: URL(string: url)!))
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                if let c = loader.continuation { loader.continuation = nil; c.resume(throwing: TunnelError.timeout) }
            }
        }
        withExtendedLifetime(loader) {}
        return webView
    }

    func testBaselineWithoutProxy() async throws {
        _ = try await load("https://example.com/", store: .nonPersistent())
    }

    func testProxySetBeforeFirstLoad() async throws {
        let port = try await startEngine()
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [config(port: port)]
        _ = try await load("https://example.com/", store: store)
        print("DIAG before-first-load tunnels: \(log.all)")
        XCTAssertTrue(log.all.contains("example.com"), "\(log.all)")
    }

    func testPlainHTTPThroughProxy() async throws {
        let port = try await startEngine()
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [config(port: port)]
        _ = try await load("http://example.com/", store: store)
        print("DIAG plain-http tunnels: \(log.all)")
        XCTAssertTrue(log.all.contains("example.com"), "\(log.all)")
    }

    /// What the app does at launch: placeholder port first, the real one once the engine is up.
    func testProxyChangedBeforeFirstLoad() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        store.proxyConfigurations = [config(port: 9)]
        let port = try await startEngine()
        store.proxyConfigurations = [config(port: port)]
        _ = try await load("https://example.com/", store: store)
        print("DIAG changed-before-load tunnels: \(log.all)")
        XCTAssertTrue(log.all.contains("example.com"), "\(log.all)")
    }

    /// Switching modes at runtime: a store that already loaded a page directly, then gets a proxy.
    func testProxyChangedAfterALoad() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        _ = try await load("https://example.com/", store: store)
        let port = try await startEngine()
        store.proxyConfigurations = [config(port: port)]
        _ = try await load("https://example.org/", store: store)
        print("DIAG changed-after-load tunnels: \(log.all)")
        XCTAssertTrue(log.all.contains("example.org"), "\(log.all)")
    }
}
