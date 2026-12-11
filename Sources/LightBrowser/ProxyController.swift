import AppKit
import Foundation
import LightBrowserCore
import Network
import WebKit

/// Owns the proxy settings, the embedded local tunnelling engine, and wires them into WebKit.
@MainActor
final class ProxyController: ObservableObject {
    @Published private(set) var settings: ProxySettings
    @Published private(set) var localPort: UInt16?
    @Published private(set) var engineError: String?
    @Published private(set) var loadMessage: String?

    let store: ProxySettingsStore
    let runtime: ProxyRuntime
    private let server: LocalProxyServer
    private var dataStores: [WKWebsiteDataStore] = []

    init(store: ProxySettingsStore = ProxySettingsStore()) {
        self.store = store
        let result = store.load()
        _settings = Published(initialValue: result.settings)
        runtime = ProxyRuntime(settings: result.settings)
        server = LocalProxyServer(runtime: runtime)
        if case let .failed(_, message) = result { loadMessage = message }
        startEngine()
    }

    var router: ProxyRouter { settings.router }

    /// Route the address-bar pill should show for a host.
    func resolution(for host: String?) -> RouteResolution {
        guard let host, !host.isEmpty else {
            return settings.mode == .forceProxy ? settings.resolve(host: "") : .direct
        }
        return settings.resolve(host: host)
    }

    // MARK: Settings

    func apply(_ newSettings: ProxySettings) {
        settings = newSettings
        runtime.settings = newSettings
        do {
            try store.save(newSettings)
            loadMessage = nil
        } catch {
            loadMessage = "Could not save \(store.fileURL.path): \(error.localizedDescription)"
        }
        updateDataStores()
    }

    func setMode(_ mode: ProxyMode) {
        var s = settings
        s.mode = mode
        apply(s)
    }

    /// Re-reads the JSON file (for edits made in a text editor).
    func reloadFromDisk() {
        let result = store.load()
        settings = result.settings
        runtime.settings = result.settings
        if case let .failed(_, message) = result { loadMessage = message } else { loadMessage = nil }
        updateDataStores()
    }

    func revealConfigFile() {
        if !FileManager.default.fileExists(atPath: store.fileURL.path) { try? store.save(settings) }
        NSWorkspace.shared.activateFileViewerSelecting([store.fileURL])
    }

    func openConfigFile() {
        if !FileManager.default.fileExists(atPath: store.fileURL.path) { try? store.save(settings) }
        NSWorkspace.shared.open(store.fileURL)
    }

    // MARK: WebKit wiring

    /// Registers a data store so its proxy configuration follows the settings.
    func attach(_ dataStore: WKWebsiteDataStore) {
        dataStores.removeAll { $0 === dataStore }
        dataStores.append(dataStore)
        configure(dataStore)
    }

    func detach(_ dataStore: WKWebsiteDataStore) {
        dataStores.removeAll { $0 === dataStore }
    }

    private func updateDataStores() {
        dataStores.forEach(configure)
    }

    /// Direct mode: WebKit talks to the network itself. Otherwise every connection goes to the
    /// local engine on 127.0.0.1, which applies the rules per host. The proxy setting lives
    /// only on this data store: nothing outside the browser process is changed.
    private func configure(_ dataStore: WKWebsiteDataStore) {
        guard settings.mode != .direct else {
            dataStore.proxyConfigurations = []
            return
        }
        // Fail closed while the engine is not listening: point at the (closed) discard port
        // so nothing that should be proxied can leak out directly.
        let port = localPort.flatMap { NWEndpoint.Port(rawValue: $0) } ?? NWEndpoint.Port(rawValue: 9)!
        let endpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: port)
        let configuration = ProxyConfiguration(httpCONNECTProxy: endpoint)
        dataStore.proxyConfigurations = [configuration]
    }

    private func startEngine() {
        server.start(port: 0) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let port):
                    self.localPort = port
                    self.engineError = nil
                case .failure(let error):
                    self.localPort = nil
                    self.engineError = "Local proxy engine failed to start: \(error)"
                }
                self.updateDataStores()
            }
        }
    }

    func shutdown() {
        server.stop()
    }
}
