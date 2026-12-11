import XCTest
@testable import LightBrowserCore

final class RuleMatcherTests: XCTestCase {
    func testLeadingWildcardSuffix() {
        let m = RuleMatcher(rules: [ProxyRule(pattern: "*.onion")])
        XCTAssertTrue(m.matches(host: "abc.onion"))
        XCTAssertTrue(m.matches(host: "deep.sub.abc.onion"))
        XCTAssertTrue(m.matches(host: "ABC.ONION"))
        XCTAssertTrue(m.matches(host: "abc.onion."))
        XCTAssertFalse(m.matches(host: "onion.com"))
        XCTAssertFalse(m.matches(host: "abc.onion.example.com"))
    }

    func testStarDotAlsoMatchesBareDomain() {
        let m = RuleMatcher(rules: [ProxyRule(pattern: "*.example.com")])
        XCTAssertTrue(m.matches(host: "example.com"))
        XCTAssertTrue(m.matches(host: "www.example.com"))
        XCTAssertFalse(m.matches(host: "badexample.com"))
        XCTAssertFalse(m.matches(host: "example.com.evil.net"))
    }

    func testContainsWildcard() {
        let m = RuleMatcher(rules: [ProxyRule(pattern: "*example.com*")])
        XCTAssertTrue(m.matches(host: "example.com"))
        XCTAssertTrue(m.matches(host: "myexample.com"))
        XCTAssertTrue(m.matches(host: "www.example.com.cdn.net"))
        XCTAssertFalse(m.matches(host: "example.org"))
    }

    func testQuestionMarkAndExactPatterns() {
        let m = RuleMatcher(rules: [ProxyRule(pattern: "host?.internal"), ProxyRule(pattern: "exact.lan")])
        XCTAssertTrue(m.matches(host: "host1.internal"))
        XCTAssertFalse(m.matches(host: "host12.internal"))
        XCTAssertTrue(m.matches(host: "exact.lan"))
        XCTAssertFalse(m.matches(host: "notexact.lan"))
    }

    func testPatternsWithSchemeAndPathAreReducedToHost() {
        let m = RuleMatcher(rules: [ProxyRule(pattern: "https://*.corp.example/some/path")])
        XCTAssertTrue(m.matches(host: "wiki.corp.example"))
    }

    func testRegexRules() {
        let m = RuleMatcher(rules: [ProxyRule(pattern: #"^(.+\.)?internal$"#, kind: .regex)])
        XCTAssertTrue(m.matches(host: "internal"))
        XCTAssertTrue(m.matches(host: "git.INTERNAL"))
        XCTAssertFalse(m.matches(host: "internal.com"))
    }

    func testInvalidRegexNeverMatchesAndReportsError() {
        let rule = ProxyRule(pattern: "([unclosed", kind: .regex)
        XCTAssertNotNil(rule.validationError)
        XCTAssertFalse(RuleMatcher(rules: [rule]).matches(host: "([unclosed"))
        XCTAssertNil(ProxyRule(pattern: "*.ok").validationError)
        XCTAssertNotNil(ProxyRule(pattern: "  ").validationError)
    }

    func testDisabledRulesAreIgnored() {
        let m = RuleMatcher(rules: [ProxyRule(pattern: "*.onion", enabled: false)])
        XCTAssertFalse(m.matches(host: "abc.onion"))
    }

    func testFirstMatchWins() {
        let rules = [
            ProxyRule(pattern: "public.example.com", action: .direct),
            ProxyRule(pattern: "*.example.com", action: .proxy)
        ]
        let router = ProxyRouter(mode: .autoRoute, rules: rules)
        XCTAssertEqual(router.decision(for: "public.example.com"), .direct)
        XCTAssertEqual(router.decision(for: "secret.example.com"), .proxy)
        XCTAssertEqual(router.decision(for: "other.org"), .direct)
    }

    func testModes() {
        let rules = [ProxyRule(pattern: "*.onion")]
        XCTAssertEqual(ProxyRouter(mode: .direct, rules: rules).decision(for: "a.onion"), .direct)
        XCTAssertEqual(ProxyRouter(mode: .forceProxy, rules: rules).decision(for: "example.com"), .proxy)
        XCTAssertEqual(ProxyRouter(mode: .autoRoute, rules: rules).decision(for: "a.onion"), .proxy)
        XCTAssertEqual(ProxyRouter(mode: .autoRoute, rules: rules).decision(for: "example.com"), .direct)
    }

    func testResolutionFailsClosedWithoutUpstream() {
        var settings = ProxySettings(mode: .autoRoute, upstream: nil, rules: [ProxyRule(pattern: "*.onion")])
        XCTAssertEqual(settings.resolve(host: "example.com"), .direct)
        guard case .blocked = settings.resolve(host: "x.onion") else { return XCTFail("expected blocked") }
        let upstream = UpstreamProxy(type: .socks5, host: "127.0.0.1", port: 9050)
        settings.upstream = upstream
        XCTAssertEqual(settings.resolve(host: "x.onion"), .upstream(upstream))
    }

    func testIPv6HostsNormalize() {
        let m = RuleMatcher(rules: [ProxyRule(pattern: "fd00:*")])
        XCTAssertTrue(m.matches(host: "[fd00::1]"))
    }

    func testGlobMatcherEdgeCases() {
        func g(_ p: String, _ t: String) -> Bool { RuleMatcher.globMatch(Array(p), Array(t)) }
        XCTAssertTrue(g("*", ""))
        XCTAssertTrue(g("*", "anything"))
        XCTAssertTrue(g("a*b*c", "aXXbYYc"))
        XCTAssertFalse(g("a*b*c", "aXXbYY"))
        XCTAssertTrue(g("**a", "bba"))
        XCTAssertFalse(g("", "a"))
        XCTAssertTrue(g("", ""))
        // Pathological backtracking input finishes quickly.
        XCTAssertFalse(g(String(repeating: "*a", count: 30) + "b", String(repeating: "a", count: 2000)))
    }
}

final class ProxySettingsTests: XCTestCase {
    func testLenientDecoding() throws {
        let json = """
        {
          "mode": "auto",
          "upstream": { "type": "socks", "host": "127.0.0.1", "port": 9050, "username": "u", "password": "p" },
          "rules": [
            { "pattern": "*.onion" },
            { "pattern": "/^git\\\\./", "action": "direct" },
            { "pattern": "*.internal", "type": "wildcard", "enabled": false }
          ]
        }
        """
        let s = try ProxySettings.decode(from: Data(json.utf8))
        XCTAssertEqual(s.mode, .autoRoute)
        XCTAssertEqual(s.upstream, UpstreamProxy(type: .socks5, host: "127.0.0.1", port: 9050, username: "u", password: "p"))
        XCTAssertEqual(s.rules.count, 3)
        XCTAssertEqual(s.rules[0].action, .proxy)
        XCTAssertEqual(s.rules[0].kind, .wildcard)
        XCTAssertEqual(s.rules[1].kind, .regex)
        XCTAssertEqual(s.rules[1].pattern, #"^git\."#)
        XCTAssertEqual(s.rules[1].action, .direct)
        XCTAssertFalse(s.rules[2].enabled)
    }

    func testModeAliases() throws {
        for (raw, mode) in [("direct", ProxyMode.direct), ("force", .forceProxy), ("forceProxy", .forceProxy),
                            ("autoRoute", .autoRoute), ("auto-route", .autoRoute)] {
            let s = try ProxySettings.decode(from: Data("{\"mode\":\"\(raw)\"}".utf8))
            XCTAssertEqual(s.mode, mode, raw)
        }
        XCTAssertThrowsError(try ProxySettings.decode(from: Data("{\"mode\":\"sideways\"}".utf8)))
    }

    func testRoundTripThroughStore() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProxySettingsStore(fileURL: dir.appendingPathComponent("nested/proxy-rules.json"))

        guard case .createdDefaults(let defaults) = store.load() else { return XCTFail("expected defaults") }
        XCTAssertEqual(defaults.mode, ProxySettings.defaults.mode)
        XCTAssertEqual(defaults.rules.map(\.pattern), ["*.onion", "*.internal"])

        let custom = ProxySettings(mode: .forceProxy,
                                   upstream: UpstreamProxy(type: .httpConnect, host: "proxy.lan", port: 3128),
                                   rules: [ProxyRule(pattern: "*example.com*", action: .direct)])
        try store.save(custom)
        guard case .loaded(let loaded) = store.load() else { return XCTFail("expected loaded") }
        XCTAssertEqual(loaded.mode, custom.mode)
        XCTAssertEqual(loaded.upstream, custom.upstream)
        XCTAssertEqual(loaded.rules.map(\.pattern), ["*example.com*"])
        XCTAssertEqual(loaded.rules.map(\.action), [.direct])

        let attributes = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testMalformedFileIsNotOverwritten() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("proxy-rules.json")
        try Data("{ not json".utf8).write(to: url)
        guard case .failed = ProxySettingsStore(fileURL: url).load() else { return XCTFail("expected failure") }
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "{ not json")
    }
}
