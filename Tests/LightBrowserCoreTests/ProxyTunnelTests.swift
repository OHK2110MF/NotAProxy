#if canImport(Network)
import Network
import XCTest
@testable import LightBrowserCore

/// A tiny scripted TCP server on 127.0.0.1 used to impersonate upstream proxies and origin servers.
final class FakeServer: @unchecked Sendable {
    typealias Handler = @Sendable (ConnectionReader) async throws -> Void

    let listener: NWListener
    let queue = DispatchQueue(label: "fake-server")
    private(set) var port: UInt16 = 0
    private let handler: Handler

    init(handler: @escaping Handler) throws {
        self.handler = handler
        listener = try LocalProxyServer.makeLoopbackListener(port: 0)
    }

    func start() async throws -> UInt16 {
        let bound: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = OnceFlag()
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if once.claim() { cont.resume(returning: listener.port?.rawValue ?? 0) }
                case .failed(let error):
                    if once.claim() { cont.resume(throwing: error) }
                default: break
                }
            }
            listener.newConnectionHandler = { [handler, queue] connection in
                connection.start(queue: queue)
                let reader = ConnectionReader(connection)
                Task {
                    do { try await handler(reader) } catch {}
                    // Leave the close to the handler / peer on success; always clean up eventually.
                }
            }
            listener.start(queue: queue)
        }
        port = bound
        return bound
    }

    func stop() { listener.cancel() }

    /// Echo every byte back until the peer closes.
    static func echo(_ reader: ConnectionReader) async throws {
        let leftover = reader.takeBuffered()
        if !leftover.isEmpty { try await reader.connection.sendAsync(leftover) }
        while true {
            let chunk = try await reader.read(exactly: 1)
            let more = reader.takeBuffered()
            try await reader.connection.sendAsync(chunk + more)
        }
    }
}

/// Thread-safe recorder for what a fake server observed.
final class Recorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    subscript(key: String) -> String? {
        get { lock.lock(); defer { lock.unlock() }; return values[key] }
        set { lock.lock(); values[key] = newValue; lock.unlock() }
    }
}

final class ProxyTunnelTests: XCTestCase {
    private var servers: [FakeServer] = []
    private var proxy: LocalProxyServer?

    override func tearDown() {
        servers.forEach { $0.stop() }
        servers = []
        proxy?.stop()
        proxy = nil
        super.tearDown()
    }

    private func startServer(_ handler: @escaping FakeServer.Handler) async throws -> UInt16 {
        let server = try FakeServer(handler: handler)
        servers.append(server)
        return try await server.start()
    }

    private func startProxy(_ settings: ProxySettings) async throws -> UInt16 {
        let runtime = ProxyRuntime(settings: settings)
        let server = LocalProxyServer(runtime: runtime)
        proxy = server
        return try await server.start(port: 0)
    }

    /// Connects to the local proxy as WebKit would and returns a reader on the client socket.
    private func connectClient(to port: UInt16) async throws -> ConnectionReader {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        try await connection.startAndWait(queue: DispatchQueue(label: "test-client"))
        return ConnectionReader(connection)
    }

    private func openTunnel(proxyPort: UInt16, target: String) async throws -> (ConnectionReader, String) {
        let client = try await connectClient(to: proxyPort)
        try await client.connection.sendAsync(Data("CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n".utf8))
        let head = String(decoding: try await client.readHTTPHead(), as: UTF8.self)
        return (client, head)
    }

    private func assertEcho(_ client: ConnectionReader, _ message: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await client.connection.sendAsync(Data(message.utf8))
        let echoed = try await client.read(exactly: message.utf8.count)
        XCTAssertEqual(String(decoding: echoed, as: UTF8.self), message, file: file, line: line)
    }

    // MARK: Tests

    func testListenerIsLoopbackOnlyAndReportsPort() async throws {
        let port = try await startProxy(ProxySettings(mode: .direct))
        XCTAssertGreaterThan(port, 0)
        XCTAssertEqual(proxy?.port, port)
    }

    func testDirectConnectTunnel() async throws {
        let echoPort = try await startServer { reader in try await FakeServer.echo(reader) }
        let proxyPort = try await startProxy(ProxySettings(mode: .direct))

        let (client, head) = try await openTunnel(proxyPort: proxyPort, target: "127.0.0.1:\(echoPort)")
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 200"), head)
        try await assertEcho(client, "hello through a direct tunnel")
        try await assertEcho(client, "second message")
        client.connection.cancel()
    }

    func testSOCKS5UpstreamWithUsernamePassword() async throws {
        let seen = Recorder()
        let socksPort = try await startServer { reader in
            let conn = reader.connection
            // Greeting
            let greet = [UInt8](try await reader.read(exactly: 2))
            let methods = [UInt8](try await reader.read(exactly: Int(greet[1])))
            guard greet[0] == 5, methods.contains(0x02) else { conn.cancel(); return }
            try await conn.sendAsync(Data([0x05, 0x02]))
            // RFC 1929 auth
            let authHead = [UInt8](try await reader.read(exactly: 2))
            let user = String(decoding: try await reader.read(exactly: Int(authHead[1])), as: UTF8.self)
            let plen = [UInt8](try await reader.read(exactly: 1))[0]
            let pass = String(decoding: try await reader.read(exactly: Int(plen)), as: UTF8.self)
            seen["auth"] = "\(user):\(pass)"
            guard user == "alice", pass == "s3cret" else {
                try await conn.sendAsync(Data([0x01, 0x01])); conn.cancel(); return
            }
            try await conn.sendAsync(Data([0x01, 0x00]))
            // CONNECT request
            let req = [UInt8](try await reader.read(exactly: 5))
            guard req[0] == 5, req[1] == 1, req[3] == 3 else { conn.cancel(); return }
            let name = String(decoding: try await reader.read(exactly: Int(req[4])), as: UTF8.self)
            let portBytes = [UInt8](try await reader.read(exactly: 2))
            seen["target"] = "\(name):\(Int(portBytes[0]) << 8 | Int(portBytes[1]))"
            try await conn.sendAsync(Data([0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]))
            try await FakeServer.echo(reader)
        }

        let settings = ProxySettings(
            mode: .autoRoute,
            upstream: UpstreamProxy(type: .socks5, host: "127.0.0.1", port: socksPort, username: "alice", password: "s3cret"),
            rules: [ProxyRule(pattern: "*.onion")]
        )
        let proxyPort = try await startProxy(settings)

        let (client, head) = try await openTunnel(proxyPort: proxyPort, target: "exampleonionaddress.onion:80")
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 200"), head)
        try await assertEcho(client, "GET / over socks5")
        XCTAssertEqual(seen["auth"], "alice:s3cret")
        XCTAssertEqual(seen["target"], "exampleonionaddress.onion:80")
        client.connection.cancel()
    }

    func testSOCKS5WrongPasswordFailsWith502() async throws {
        let socksPort = try await startServer { reader in
            let conn = reader.connection
            let greet = [UInt8](try await reader.read(exactly: 2))
            _ = try await reader.read(exactly: Int(greet[1]))
            try await conn.sendAsync(Data([0x05, 0x02]))
            let authHead = [UInt8](try await reader.read(exactly: 2))
            _ = try await reader.read(exactly: Int(authHead[1]))
            let plen = [UInt8](try await reader.read(exactly: 1))[0]
            _ = try await reader.read(exactly: Int(plen))
            try await conn.sendAsync(Data([0x01, 0x01]))
        }
        let proxyPort = try await startProxy(ProxySettings(
            mode: .forceProxy,
            upstream: UpstreamProxy(type: .socks5, host: "127.0.0.1", port: socksPort, username: "alice", password: "wrong")
        ))
        let (client, head) = try await openTunnel(proxyPort: proxyPort, target: "example.com:443")
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 502"), head)
        client.connection.cancel()
    }

    func testHTTPConnectUpstreamWithBasicAuth() async throws {
        let seen = Recorder()
        let upstreamPort = try await startServer { reader in
            let head = try HTTPRequestHead.parse(try await reader.readHTTPHead())
            seen["line"] = "\(head.method) \(head.target)"
            seen["auth"] = head.header("Proxy-Authorization")
            try await reader.connection.sendAsync(Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8))
            try await FakeServer.echo(reader)
        }
        let proxyPort = try await startProxy(ProxySettings(
            mode: .forceProxy,
            upstream: UpstreamProxy(type: .httpConnect, host: "127.0.0.1", port: upstreamPort, username: "bob", password: "pw")
        ))

        let (client, head) = try await openTunnel(proxyPort: proxyPort, target: "secret.internal:443")
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 200"), head)
        try await assertEcho(client, "tls bytes would go here")
        XCTAssertEqual(seen["line"], "CONNECT secret.internal:443")
        XCTAssertEqual(seen["auth"], "Basic " + Data("bob:pw".utf8).base64EncodedString())
        client.connection.cancel()
    }

    func testHTTPConnectUpstreamRejection() async throws {
        let upstreamPort = try await startServer { reader in
            _ = try await reader.readHTTPHead()
            try await reader.connection.sendAsync(Data("HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n".utf8))
        }
        let proxyPort = try await startProxy(ProxySettings(
            mode: .forceProxy,
            upstream: UpstreamProxy(type: .httpConnect, host: "127.0.0.1", port: upstreamPort)
        ))
        let (client, head) = try await openTunnel(proxyPort: proxyPort, target: "example.com:443")
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 502"), head)
        client.connection.cancel()
    }

    func testAutoRouteSendsUnmatchedHostsDirect() async throws {
        let echoPort = try await startServer { reader in try await FakeServer.echo(reader) }
        // Upstream that must never be used: it closes immediately.
        let upstreamPort = try await startServer { reader in reader.connection.cancel() }
        let proxyPort = try await startProxy(ProxySettings(
            mode: .autoRoute,
            upstream: UpstreamProxy(type: .socks5, host: "127.0.0.1", port: upstreamPort),
            rules: [ProxyRule(pattern: "*.onion")]
        ))
        let (client, head) = try await openTunnel(proxyPort: proxyPort, target: "127.0.0.1:\(echoPort)")
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 200"), head)
        try await assertEcho(client, "not proxied")
        client.connection.cancel()
    }

    func testProxiedHostWithoutUpstreamIsBlocked() async throws {
        let proxyPort = try await startProxy(ProxySettings(mode: .forceProxy, upstream: nil))
        let (client, head) = try await openTunnel(proxyPort: proxyPort, target: "example.com:443")
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 403"), head)
        client.connection.cancel()
    }

    func testPlainHTTPAbsoluteFormIsForwarded() async throws {
        let originPort = try await startServer { reader in
            let head = try HTTPRequestHead.parse(try await reader.readHTTPHead())
            let body = "\(head.method) \(head.target) host=\(head.header("Host") ?? "-") conn=\(head.header("Connection") ?? "-") proxyconn=\(head.header("Proxy-Connection") ?? "-")"
            let response = "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            try await reader.connection.sendAsync(Data(response.utf8))
            reader.connection.sendEndOfStream()
        }
        let proxyPort = try await startProxy(ProxySettings(mode: .direct))
        let client = try await connectClient(to: proxyPort)
        let request = "GET http://127.0.0.1:\(originPort)/hello?x=1 HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\nProxy-Connection: keep-alive\r\n\r\n"
        try await client.connection.sendAsync(Data(request.utf8))
        let response = String(decoding: try await client.readToEnd(), as: UTF8.self)
        XCTAssertTrue(response.hasPrefix("HTTP/1.1 200 OK"), response)
        XCTAssertTrue(response.contains("GET /hello?x=1 host=127.0.0.1:\(originPort) conn=close proxyconn=-"), response)
        client.connection.cancel()
    }

    func testMalformedRequestGets400() async throws {
        let proxyPort = try await startProxy(ProxySettings(mode: .direct))
        let client = try await connectClient(to: proxyPort)
        try await client.connection.sendAsync(Data("GET /relative HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
        let head = String(decoding: try await client.readHTTPHead(), as: UTF8.self)
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 400"), head)
        client.connection.cancel()
    }

    func testRefusesToProxyToItself() async throws {
        let proxyPort = try await startProxy(ProxySettings(mode: .direct))
        let (client, head) = try await openTunnel(proxyPort: proxyPort, target: "127.0.0.1:\(proxyPort)")
        XCTAssertTrue(head.hasPrefix("HTTP/1.1 508"), head)
        client.connection.cancel()
    }
}
#endif
