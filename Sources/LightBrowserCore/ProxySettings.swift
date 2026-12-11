import Foundation

/// The protocol spoken to the upstream proxy server.
public enum UpstreamProtocol: String, CaseIterable, Codable, Sendable {
    case socks5
    case httpConnect

    public var displayName: String {
        switch self {
        case .socks5: return "SOCKS5"
        case .httpConnect: return "HTTP CONNECT"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw.lowercased().replacingOccurrences(of: "-", with: "").replacingOccurrences(of: "_", with: "") {
        case "socks5", "socks", "socks5h": self = .socks5
        case "httpconnect", "http", "connect", "https": self = .httpConnect
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown upstream type '\(raw)'"))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }
}

/// An upstream tunnelling proxy (e.g. Tor's SOCKS port, an SSH `-D` tunnel, a corporate CONNECT proxy).
public struct UpstreamProxy: Equatable, Codable, Sendable {
    public var type: UpstreamProtocol
    public var host: String
    public var port: UInt16
    public var username: String
    public var password: String

    public init(type: UpstreamProtocol, host: String, port: UInt16, username: String = "", password: String = "") {
        self.type = type
        self.host = host
        self.port = port
        self.username = username
        self.password = password
    }

    enum CodingKeys: String, CodingKey { case type, host, port, username, password }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decodeIfPresent(UpstreamProtocol.self, forKey: .type) ?? .socks5
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 0
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? ""
        password = try c.decodeIfPresent(String.self, forKey: .password) ?? ""
    }

    public var isValid: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty && port > 0
    }

    public var hasCredentials: Bool { !username.isEmpty }

    public var summary: String {
        "\(type.displayName) \(host):\(port)\(hasCredentials ? " (auth)" : "")"
    }
}

/// Everything persisted in `~/.config/lightbrowser/proxy-rules.json`.
public struct ProxySettings: Equatable, Codable, Sendable {
    public var mode: ProxyMode
    public var upstream: UpstreamProxy?
    public var rules: [ProxyRule]

    public init(mode: ProxyMode = .autoRoute, upstream: UpstreamProxy? = nil, rules: [ProxyRule] = []) {
        self.mode = mode
        self.upstream = upstream
        self.rules = rules
    }

    enum CodingKeys: String, CodingKey { case mode, upstream, rules }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        mode = try c.decodeIfPresent(ProxyMode.self, forKey: .mode) ?? .autoRoute
        upstream = try c.decodeIfPresent(UpstreamProxy.self, forKey: .upstream)
        rules = try c.decodeIfPresent([ProxyRule].self, forKey: .rules) ?? []
    }

    /// Sensible first-run defaults: route onion and *.internal hosts through a local Tor SOCKS port.
    public static let defaults = ProxySettings(
        mode: .autoRoute,
        upstream: UpstreamProxy(type: .socks5, host: "127.0.0.1", port: 9050),
        rules: [
            ProxyRule(pattern: "*.onion", action: .proxy),
            ProxyRule(pattern: "*.internal", action: .proxy)
        ]
    )

    public var router: ProxyRouter { ProxyRouter(mode: mode, rules: rules) }

    /// The upstream to use, if one is configured and complete.
    public var usableUpstream: UpstreamProxy? {
        guard let upstream, upstream.isValid else { return nil }
        return upstream
    }

    /// Final routing for a host, including the "proxy wanted but nothing configured" case.
    public func resolve(host: String) -> RouteResolution {
        switch router.decision(for: host) {
        case .direct:
            return .direct
        case .proxy:
            guard let upstream = usableUpstream else {
                return .blocked(reason: "This host is routed to the proxy, but no upstream proxy is configured.")
            }
            return .upstream(upstream)
        }
    }

    public func encodedJSON() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(self)
    }

    public static func decode(from data: Data) throws -> ProxySettings {
        try JSONDecoder().decode(ProxySettings.self, from: data)
    }
}

/// Where a connection actually goes.
public enum RouteResolution: Equatable, Sendable {
    case direct
    case upstream(UpstreamProxy)
    /// Fail closed: the rules want a proxy but none is usable, so nothing leaks out directly.
    case blocked(reason: String)

    public var isProxied: Bool {
        if case .upstream = self { return true }
        return false
    }
}

/// Reads and writes the JSON rules file.
public struct ProxySettingsStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL = ProxySettingsStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    /// `~/.config/lightbrowser/proxy-rules.json`
    public static var defaultFileURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("lightbrowser", isDirectory: true)
            .appendingPathComponent("proxy-rules.json", isDirectory: false)
    }

    public enum LoadResult: Equatable {
        case loaded(ProxySettings)
        case createdDefaults(ProxySettings)
        case failed(ProxySettings, message: String)

        public var settings: ProxySettings {
            switch self {
            case .loaded(let s), .createdDefaults(let s), .failed(let s, _): return s
            }
        }
    }

    /// Loads the file, writing defaults on first run. A malformed file is never overwritten.
    public func load() -> LoadResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else {
            let defaults = ProxySettings.defaults
            try? save(defaults)
            return .createdDefaults(defaults)
        }
        do {
            let data = try Data(contentsOf: fileURL)
            return .loaded(try ProxySettings.decode(from: data))
        } catch {
            return .failed(.defaults, message: "Could not read \(fileURL.path): \(error.localizedDescription)")
        }
    }

    /// Atomically writes the settings, readable only by the current user (it may hold a password).
    public func save(_ settings: ProxySettings) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try settings.encodedJSON().write(to: fileURL, options: [.atomic])
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
