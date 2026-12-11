import Foundation

/// Errors raised by the tunnelling engine and its protocol codecs.
public enum TunnelError: Error, Equatable, CustomStringConvertible {
    case malformedRequest(String)
    case headerTooLarge
    case connectionClosed
    case timeout
    case invalidTarget(String)
    case socksProtocol(String)
    case socksAuthRejected
    case socksNoAcceptableMethod
    case socksConnectFailed(code: UInt8)
    case httpProxyRejected(status: Int)
    case network(String)

    public var description: String {
        switch self {
        case .malformedRequest(let m): return "Malformed request: \(m)"
        case .headerTooLarge: return "Header too large"
        case .connectionClosed: return "Connection closed unexpectedly"
        case .timeout: return "Timed out"
        case .invalidTarget(let t): return "Invalid target '\(t)'"
        case .socksProtocol(let m): return "SOCKS5 protocol error: \(m)"
        case .socksAuthRejected: return "SOCKS5 username/password rejected"
        case .socksNoAcceptableMethod: return "SOCKS5 server accepted no offered auth method"
        case .socksConnectFailed(let code): return "SOCKS5 connect failed: \(SOCKS5.replyDescription(code))"
        case .httpProxyRejected(let status): return "Upstream HTTP proxy answered \(status)"
        case .network(let m): return "Network error: \(m)"
        }
    }
}

/// A host + port pair as written in `CONNECT host:port` or a URL authority.
public struct HostPort: Equatable, Sendable, CustomStringConvertible {
    public var host: String
    public var port: UInt16

    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    /// Parses `host`, `host:port`, `[v6]`, `[v6]:port`. Brackets are removed from `host`.
    public static func parse(_ text: String, defaultPort: UInt16?) -> HostPort? {
        let s = text.trimmingCharacters(in: .whitespaces)
        guard !s.isEmpty else { return nil }
        if s.hasPrefix("[") {
            guard let close = s.firstIndex(of: "]") else { return nil }
            let host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            guard !host.isEmpty else { return nil }
            if rest.isEmpty {
                guard let defaultPort else { return nil }
                return HostPort(host: host, port: defaultPort)
            }
            guard rest.hasPrefix(":"), let port = UInt16(rest.dropFirst()), port > 0 else { return nil }
            return HostPort(host: host, port: port)
        }
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        switch parts.count {
        case 1:
            guard let defaultPort else { return nil }
            return HostPort(host: s, port: defaultPort)
        case 2:
            guard !parts[0].isEmpty, let port = UInt16(parts[1]), port > 0 else { return nil }
            return HostPort(host: String(parts[0]), port: port)
        default:
            return nil
        }
    }

    public var isIPv6Literal: Bool { host.contains(":") }

    /// `host:port`, bracketing IPv6 literals.
    public var authority: String { isIPv6Literal ? "[\(host)]:\(port)" : "\(host):\(port)" }

    public var description: String { authority }
}

// MARK: - SOCKS5 (RFC 1928 / RFC 1929)

public enum SOCKS5 {
    public static let version: UInt8 = 0x05
    public static let methodNoAuth: UInt8 = 0x00
    public static let methodUserPass: UInt8 = 0x02
    public static let methodNoAcceptable: UInt8 = 0xFF
    public static let commandConnect: UInt8 = 0x01
    public static let addressIPv4: UInt8 = 0x01
    public static let addressDomain: UInt8 = 0x03
    public static let addressIPv6: UInt8 = 0x04

    /// Client greeting. Offers username/password only when credentials are present.
    public static func greeting(offerUserPass: Bool) -> [UInt8] {
        offerUserPass ? [version, 2, methodNoAuth, methodUserPass] : [version, 1, methodNoAuth]
    }

    /// Parses the 2-byte method selection reply.
    public static func parseMethodSelection(_ bytes: [UInt8]) throws -> UInt8 {
        guard bytes.count == 2 else { throw TunnelError.socksProtocol("short method selection") }
        guard bytes[0] == version else { throw TunnelError.socksProtocol("bad version \(bytes[0])") }
        if bytes[1] == methodNoAcceptable { throw TunnelError.socksNoAcceptableMethod }
        guard bytes[1] == methodNoAuth || bytes[1] == methodUserPass else {
            throw TunnelError.socksProtocol("unsupported method \(bytes[1])")
        }
        return bytes[1]
    }

    /// RFC 1929 username/password sub-negotiation request.
    public static func userPassRequest(username: String, password: String) throws -> [UInt8] {
        let u = Array(username.utf8), p = Array(password.utf8)
        guard (1...255).contains(u.count) else { throw TunnelError.socksProtocol("username must be 1-255 bytes") }
        guard p.count <= 255 else { throw TunnelError.socksProtocol("password must be at most 255 bytes") }
        return [0x01, UInt8(u.count)] + u + [UInt8(p.count)] + p
    }

    public static func parseUserPassReply(_ bytes: [UInt8]) throws {
        guard bytes.count == 2 else { throw TunnelError.socksProtocol("short auth reply") }
        guard bytes[0] == 0x01 else { throw TunnelError.socksProtocol("bad auth version \(bytes[0])") }
        guard bytes[1] == 0x00 else { throw TunnelError.socksAuthRejected }
    }

    /// CONNECT request. Host names are sent as domain names so DNS resolves at the proxy
    /// (required for `.onion`, and avoids local DNS leaks).
    public static func connectRequest(to target: HostPort) throws -> [UInt8] {
        var out: [UInt8] = [version, commandConnect, 0x00]
        if let v4 = ipv4Bytes(target.host) {
            out.append(addressIPv4)
            out += v4
        } else if let v6 = ipv6Bytes(target.host) {
            out.append(addressIPv6)
            out += v6
        } else {
            let name = Array(target.host.utf8)
            guard (1...255).contains(name.count) else { throw TunnelError.invalidTarget(target.host) }
            out.append(addressDomain)
            out.append(UInt8(name.count))
            out += name
        }
        out.append(UInt8(target.port >> 8))
        out.append(UInt8(target.port & 0xFF))
        return out
    }

    /// Given the first 5 bytes of a CONNECT reply (VER REP RSV ATYP + first address byte),
    /// returns the total reply length.
    public static func replyLength(header: [UInt8]) throws -> Int {
        guard header.count >= 5 else { throw TunnelError.socksProtocol("short reply") }
        guard header[0] == version else { throw TunnelError.socksProtocol("bad reply version \(header[0])") }
        switch header[3] {
        case addressIPv4: return 4 + 4 + 2
        case addressIPv6: return 4 + 16 + 2
        case addressDomain: return 4 + 1 + Int(header[4]) + 2
        default: throw TunnelError.socksProtocol("bad address type \(header[3])")
        }
    }

    /// Validates a complete CONNECT reply and returns the bound address.
    @discardableResult
    public static func parseConnectReply(_ bytes: [UInt8]) throws -> HostPort {
        let length = try replyLength(header: Array(bytes.prefix(5)))
        guard bytes.count == length else { throw TunnelError.socksProtocol("reply length mismatch") }
        guard bytes[1] == 0x00 else { throw TunnelError.socksConnectFailed(code: bytes[1]) }
        let port = UInt16(bytes[length - 2]) << 8 | UInt16(bytes[length - 1])
        let host: String
        switch bytes[3] {
        case addressIPv4:
            host = bytes[4..<8].map { String($0) }.joined(separator: ".")
        case addressIPv6:
            host = stride(from: 4, to: 20, by: 2)
                .map { String(UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]), radix: 16) }
                .joined(separator: ":")
        default:
            host = String(decoding: bytes[5..<(5 + Int(bytes[4]))], as: UTF8.self)
        }
        return HostPort(host: host, port: port)
    }

    public static func replyDescription(_ code: UInt8) -> String {
        switch code {
        case 0x01: return "general SOCKS server failure"
        case 0x02: return "connection not allowed by ruleset"
        case 0x03: return "network unreachable"
        case 0x04: return "host unreachable"
        case 0x05: return "connection refused"
        case 0x06: return "TTL expired"
        case 0x07: return "command not supported"
        case 0x08: return "address type not supported"
        default: return "error code \(code)"
        }
    }

    static func ipv4Bytes(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var out: [UInt8] = []
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let v = UInt8(part) else { return nil }
            out.append(v)
        }
        return out
    }

    static func ipv6Bytes(_ host: String) -> [UInt8]? {
        guard host.contains(":") else { return nil }
        var addr = in6_addr()
        let ok = host.withCString { inet_pton(AF_INET6, $0, &addr) } == 1
        guard ok else { return nil }
        return withUnsafeBytes(of: &addr) { Array($0) }
    }
}

// MARK: - HTTP CONNECT (upstream side)

public enum HTTPConnect {
    /// The request sent to an upstream HTTP proxy to open a tunnel.
    public static func request(to target: HostPort, username: String = "", password: String = "") -> Data {
        var head = "CONNECT \(target.authority) HTTP/1.1\r\n"
        head += "Host: \(target.authority)\r\n"
        if !username.isEmpty {
            let token = Data("\(username):\(password)".utf8).base64EncodedString()
            head += "Proxy-Authorization: Basic \(token)\r\n"
        }
        head += "Proxy-Connection: keep-alive\r\n"
        head += "\r\n"
        return Data(head.utf8)
    }

    /// Parses the status code out of a response head (`HTTP/1.1 200 Connection established`).
    public static func parseStatus(head: Data) throws -> Int {
        guard let text = String(data: head, encoding: .utf8) ?? String(data: head, encoding: .isoLatin1),
              let line = text.components(separatedBy: "\r\n").first else {
            throw TunnelError.malformedRequest("unreadable proxy response")
        }
        let parts = line.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2, parts[0].hasPrefix("HTTP/"), let status = Int(parts[1]) else {
            throw TunnelError.malformedRequest("bad status line '\(line)'")
        }
        return status
    }
}

// MARK: - Inbound HTTP proxy request head

/// The head of a request WebKit sends to the local proxy:
/// either `CONNECT host:443 HTTP/1.1` or an absolute-form `GET http://host/path HTTP/1.1`.
public struct HTTPRequestHead: Equatable, Sendable {
    public var method: String
    public var target: String
    public var version: String
    public var headers: [(name: String, value: String)]

    public static let terminator = Data("\r\n\r\n".utf8)

    public static func == (lhs: HTTPRequestHead, rhs: HTTPRequestHead) -> Bool {
        lhs.method == rhs.method && lhs.target == rhs.target && lhs.version == rhs.version
            && lhs.headers.map(\.name) == rhs.headers.map(\.name)
            && lhs.headers.map(\.value) == rhs.headers.map(\.value)
    }

    /// Offset just past the `\r\n\r\n` terminating the head, if fully buffered.
    public static func headLength(in data: Data) -> Int? {
        guard let range = data.range(of: terminator) else { return nil }
        return range.upperBound - data.startIndex
    }

    public static func parse(_ data: Data) throws -> HTTPRequestHead {
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw TunnelError.malformedRequest("undecodable head")
        }
        var lines = text.components(separatedBy: "\r\n")
        while lines.last == "" { lines.removeLast() }
        guard let requestLine = lines.first else { throw TunnelError.malformedRequest("empty head") }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/") else {
            throw TunnelError.malformedRequest("bad request line '\(requestLine)'")
        }
        var headers: [(name: String, value: String)] = []
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else {
                throw TunnelError.malformedRequest("bad header line")
            }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers.append((name, value))
        }
        return HTTPRequestHead(method: String(parts[0]).uppercased(), target: String(parts[1]),
                               version: String(parts[2]), headers: headers)
    }

    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    public var isConnect: Bool { method == "CONNECT" }

    /// The destination this request wants to reach.
    public func destination() throws -> HostPort {
        if isConnect {
            guard let hp = HostPort.parse(target, defaultPort: 443) else { throw TunnelError.invalidTarget(target) }
            return hp
        }
        guard let components = URLComponents(string: target),
              components.scheme?.lowercased() == "http",
              let host = components.host, !host.isEmpty else {
            throw TunnelError.invalidTarget(target)
        }
        let port = UInt16(exactly: components.port ?? 80) ?? 80
        let bareHost = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
        return HostPort(host: bareHost, port: port)
    }

    /// Rewrites an absolute-form proxy request into origin-form for the destination server,
    /// stripping hop-by-hop proxy headers and asking for `Connection: close`
    /// (one request per tunnel keeps routing per-host correct).
    public func originFormHead() throws -> Data {
        guard !isConnect else { throw TunnelError.malformedRequest("CONNECT has no origin form") }
        let dest = try destination()
        guard let components = URLComponents(string: target) else { throw TunnelError.invalidTarget(target) }
        var path = components.percentEncodedPath
        if path.isEmpty { path = "/" }
        if let q = components.percentEncodedQuery { path += "?" + q }

        let dropped: Set<String> = ["proxy-connection", "proxy-authorization", "connection", "keep-alive"]
        var out = "\(method) \(path) \(version)\r\n"
        var sawHost = false
        for (name, value) in headers where !dropped.contains(name.lowercased()) {
            if name.lowercased() == "host" { sawHost = true }
            out += "\(name): \(value)\r\n"
        }
        if !sawHost {
            let hostValue = dest.port == 80 ? (dest.isIPv6Literal ? "[\(dest.host)]" : dest.host) : dest.authority
            out += "Host: \(hostValue)\r\n"
        }
        out += "Connection: close\r\n\r\n"
        return Data(out.utf8)
    }
}

/// Minimal HTTP responses the local proxy writes back to WebKit.
public enum ProxyResponse {
    public static let connectionEstablished = Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8)

    public static func error(status: Int, reason: String, message: String) -> Data {
        let body = Data("LightBrowser proxy: \(message)\n".utf8)
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: text/plain; charset=utf-8\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        return Data(head.utf8) + body
    }
}
