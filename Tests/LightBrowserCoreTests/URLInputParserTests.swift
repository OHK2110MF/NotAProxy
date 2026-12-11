import XCTest
@testable import LightBrowserCore

final class URLInputParserTests: XCTestCase {
    private func resolved(_ input: String) -> URLInputParser.Resolution? {
        URLInputParser.resolve(input)
    }

    func testEmptyInputResolvesToNothing() {
        XCTAssertNil(resolved(""))
        XCTAssertNil(resolved("   \n "))
    }

    func testFullURLsLoadUnchanged() {
        XCTAssertEqual(resolved("https://example.com/path?q=1")?.url.absoluteString, "https://example.com/path?q=1")
        XCTAssertEqual(resolved("http://example.com")?.url.absoluteString, "http://example.com")
        XCTAssertEqual(resolved("  https://example.com  ")?.url.absoluteString, "https://example.com")
        XCTAssertEqual(resolved("about:blank")?.url.absoluteString, "about:blank")
        XCTAssertEqual(resolved("file:///tmp/index.html")?.url.absoluteString, "file:///tmp/index.html")
        XCTAssertFalse(resolved("https://example.com")!.isSearch)
    }

    func testBareDomainsGetHTTPS() {
        XCTAssertEqual(resolved("example.com")?.url.absoluteString, "https://example.com")
        XCTAssertEqual(resolved("www.apple.com/mac")?.url.absoluteString, "https://www.apple.com/mac")
        XCTAssertEqual(resolved("sub.example.co.uk:8443/x?y=z")?.url.absoluteString, "https://sub.example.co.uk:8443/x?y=z")
        XCTAssertEqual(resolved("example.com.")?.url.absoluteString, "https://example.com.")
    }

    func testLocalAndOnionHostsGetHTTP() {
        XCTAssertEqual(resolved("localhost")?.url.absoluteString, "http://localhost")
        XCTAssertEqual(resolved("localhost:8080/admin")?.url.absoluteString, "http://localhost:8080/admin")
        XCTAssertEqual(resolved("192.168.1.10")?.url.absoluteString, "http://192.168.1.10")
        XCTAssertEqual(resolved("10.0.0.1:3000")?.url.absoluteString, "http://10.0.0.1:3000")
        XCTAssertEqual(resolved("[::1]:8080")?.url.absoluteString, "http://[::1]:8080")
        XCTAssertEqual(resolved("duckduckgogg42xjoc72x3sjasowoarfbgcmvfimaftt6twagswzczad.onion")?.url.scheme, "http")
    }

    func testPlainTextBecomesDuckDuckGoSearch() throws {
        let result = try XCTUnwrap(resolved("swift programming"))
        XCTAssertTrue(result.isSearch)
        XCTAssertEqual(result.url.absoluteString, "https://duckduckgo.com/?q=swift%20programming")
    }

    func testSingleWordsAndNumbersAreSearches() {
        XCTAssertEqual(resolved("weather")?.url.absoluteString, "https://duckduckgo.com/?q=weather")
        XCTAssertEqual(resolved("3.14")?.url.absoluteString, "https://duckduckgo.com/?q=3.14")
        XCTAssertTrue(resolved("1.2.3")!.isSearch)
        XCTAssertTrue(resolved("999.1.1.1")!.isSearch)
        XCTAssertTrue(resolved("mailto:someone")!.isSearch)
    }

    func testSearchQueriesAreFullyEncoded() {
        XCTAssertEqual(resolved("c++ & rust = fun?")?.url.absoluteString,
                       "https://duckduckgo.com/?q=c%2B%2B%20%26%20rust%20%3D%20fun%3F")
        XCTAssertEqual(resolved("what is example.com")?.url.absoluteString,
                       "https://duckduckgo.com/?q=what%20is%20example.com")
        XCTAssertEqual(resolved("#hashtag")?.url.absoluteString, "https://duckduckgo.com/?q=%23hashtag")
        XCTAssertEqual(resolved("café")?.url.absoluteString, "https://duckduckgo.com/?q=caf%C3%A9")
    }

    func testSearchURLRoundTripsQuery() throws {
        let query = "a+b c/d?e=f&g#h"
        let url = URLInputParser.searchURL(for: query)
        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "duckduckgo.com")
        XCTAssertEqual(components.queryItems?.first { $0.name == "q" }?.value, query)
    }
}
