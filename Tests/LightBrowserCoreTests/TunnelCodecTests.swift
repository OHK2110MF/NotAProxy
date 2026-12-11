import XCTest
@testable import LightBrowserCore

final class TunnelCodecTests: XCTestCase {
    // MARK: HostPort

    func testHostPortParsing() {
        XCTAssertEqual(HostPort.parse("example.com:443", defaultPort: nil), HostPort(host: "example.com", port: 443))
        XCTAssertEqual(HostPort.parse("example.com", defaultPort: 80), HostPort(host: "example.com", port: 80))
        XCTAssertNil(HostPort.parse("example.com", defaultPort: nil))
        XCTAssertEqual(HostPort.parse("[::1]:8443", defaultPort: nil), HostPort(host: "::1", port: 8443))
        XCTAssertNil(HostPort.parse("example.com:0", defaultPort: nil))
        XCTAssertNil(HostPort.parse("example.com:99999", defaultPort: nil))
        XCTAssertEqual(HostPort(host: "::1", port: 80).authority, "[::1]:80")
    }

    // MARK: SOCKS5

    func testSOCKS5Greeting() {
        XCTAssertEqual(SOCKS5.greeting(offerUserPass: false), [0x05, 0x01, 0x00])
        XCTAssertEqual(SOCKS5.greeting(offerUserPass: true), [0x05, 0x02, 0x00, 0x02])
    }

    func testSOCKS5MethodSelection() throws {
        XCTAssertEqual(try SOCKS5.parseMethodSelection([0x05, 0x00]), 0x00)
        XCTAssertEqual(try SOCKS5.parseMethodSelection([0x05, 0x02]), 0x02)
        XCTAssertThrowsError(try SOCKS5.parseMethodSelection([0x05, 0xFF])) {
            XCTAssertEqual($0 as? TunnelError, .socksNoAcceptableMethod)
        }
        XCTAssertThrowsError(try SOCKS5.parseMethodSelection([0x04, 0x00]))
    }

    func testSOCKS5UserPass() throws {
        XCTAssertEqual(try SOCKS5.userPassRequest(username: "bob", password: "pw"),
                       [0x01, 3, 0x62, 0x6F, 0x62, 2, 0x70, 0x77])
        XCTAssertThrowsError(try SOCKS5.userPassRequest(username: "", password: "x"))
        XCTAssertNoThrow(try SOCKS5.parseUserPassReply([0x01, 0x00]))
        XCTAssertThrowsError(try SOCKS5.parseUserPassReply([0x01, 0x01])) {
            XCTAssertEqual($0 as? TunnelError, .socksAuthRejected)
        }
    }

    func testSOCKS5ConnectRequestUsesDomainNames() throws {
        let bytes = try SOCKS5.connectRequest(to: HostPort(host: "abc.onion", port: 443))
        XCTAssertEqual(bytes, [0x05, 0x01, 0x00, 0x03, 9] + Array("abc.onion".utf8) + [0x01, 0xBB])
    }

    func testSOCKS5ConnectRequestIPLiterals() throws {
        XCTAssertEqual(try SOCKS5.connectRequest(to: HostPort(host: "10.1.2.3", port: 80)),
                       [0x05, 0x01, 0x00, 0x01, 10, 1, 2, 3, 0x00, 0x50])
        let v6 = try SOCKS5.connectRequest(to: HostPort(host: "::1", port: 22))
        XCTAssertEqual(v6.count, 4 + 16 + 2)
        XCTAssertEqual(v6[3], 0x04)
        XCTAssertEqual(v6[19], 0x01)
        XCTAssertEqual(Array(v6.suffix(2)), [0x00, 0x16])
    }

    func testSOCKS5Replies() throws {
        let ok: [UInt8] = [0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x1F, 0x90]
        XCTAssertEqual(try SOCKS5.replyLength(header: Array(ok.prefix(5))), 10)
        XCTAssertEqual(try SOCKS5.parseConnectReply(ok), HostPort(host: "127.0.0.1", port: 8080))

        let domain: [UInt8] = [0x05, 0x00, 0x00, 0x03, 3] + Array("a.b".utf8) + [0x00, 0x50]
        XCTAssertEqual(try SOCKS5.replyLength(header: Array(domain.prefix(5))), domain.count)
        XCTAssertEqual(try SOCKS5.parseConnectReply(domain), HostPort(host: "a.b", port: 80))

        let refused: [UInt8] = [0x05, 0x05, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
        XCTAssertThrowsError(try SOCKS5.parseConnectReply(refused)) {
            XCTAssertEqual($0 as? TunnelError, .socksConnectFailed(code: 0x05))
        }
    }

    // MARK: HTTP CONNECT

    func testHTTPConnectRequestWithAuth() {
        let data = HTTPConnect.request(to: HostPort(host: "secret.internal", port: 443), username: "user", password: "pass")
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("CONNECT secret.internal:443 HTTP/1.1\r\n"))
        XCTAssertTrue(text.contains("Host: secret.internal:443\r\n"))
        XCTAssertTrue(text.contains("Proxy-Authorization: Basic dXNlcjpwYXNz\r\n"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\n"))
    }

    func testHTTPConnectRequestWithoutAuth() {
        let text = String(decoding: HTTPConnect.request(to: HostPort(host: "::1", port: 8443)), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("CONNECT [::1]:8443 HTTP/1.1\r\n"))
        XCTAssertFalse(text.contains("Proxy-Authorization"))
    }

    func testHTTPConnectStatusParsing() throws {
        XCTAssertEqual(try HTTPConnect.parseStatus(head: Data("HTTP/1.1 200 Connection established\r\n\r\n".utf8)), 200)
        XCTAssertEqual(try HTTPConnect.parseStatus(head: Data("HTTP/1.0 407 Proxy Authentication Required\r\nX: y\r\n\r\n".utf8)), 407)
        XCTAssertThrowsError(try HTTPConnect.parseStatus(head: Data("garbage\r\n\r\n".utf8)))
    }

    // MARK: Inbound request heads

    func testParseConnectHead() throws {
        let raw = Data("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\nUser-Agent: test\r\n\r\n".utf8)
        XCTAssertEqual(HTTPRequestHead.headLength(in: raw + Data("extra".utf8)), raw.count)
        let head = try HTTPRequestHead.parse(raw)
        XCTAssertTrue(head.isConnect)
        XCTAssertEqual(head.header("user-agent"), "test")
        XCTAssertEqual(try head.destination(), HostPort(host: "example.com", port: 443))
    }

    func testAbsoluteFormIsRewrittenToOriginForm() throws {
        let raw = "GET http://example.com:8080/a/b?c=d HTTP/1.1\r\nHost: example.com:8080\r\n"
            + "Proxy-Connection: keep-alive\r\nProxy-Authorization: Basic xyz\r\nAccept: */*\r\n\r\n"
        let head = try HTTPRequestHead.parse(Data(raw.utf8))
        XCTAssertEqual(try head.destination(), HostPort(host: "example.com", port: 8080))
        let rewritten = String(decoding: try head.originFormHead(), as: UTF8.self)
        XCTAssertTrue(rewritten.hasPrefix("GET /a/b?c=d HTTP/1.1\r\n"))
        XCTAssertTrue(rewritten.contains("Host: example.com:8080\r\n"))
        XCTAssertTrue(rewritten.contains("Accept: */*\r\n"))
        XCTAssertTrue(rewritten.contains("Connection: close\r\n"))
        XCTAssertFalse(rewritten.contains("Proxy-"))
        XCTAssertTrue(rewritten.hasSuffix("\r\n\r\n"))
    }

    func testAbsoluteFormDefaultsAndRejections() throws {
        let head = try HTTPRequestHead.parse(Data("GET http://example.com HTTP/1.1\r\n\r\n".utf8))
        XCTAssertEqual(try head.destination(), HostPort(host: "example.com", port: 80))
        let rewritten = String(decoding: try head.originFormHead(), as: UTF8.self)
        XCTAssertTrue(rewritten.hasPrefix("GET / HTTP/1.1\r\nHost: example.com\r\n"))

        let originForm = try HTTPRequestHead.parse(Data("GET /index.html HTTP/1.1\r\nHost: x\r\n\r\n".utf8))
        XCTAssertThrowsError(try originForm.destination())
        XCTAssertThrowsError(try HTTPRequestHead.parse(Data("NONSENSE\r\n\r\n".utf8)))
    }
}
