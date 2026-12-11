import Foundation

/// Turns whatever the user typed into the address bar into a URL to load.
///
/// - Things that already carry a scheme (`https://…`, `about:blank`, `file:///…`) load as-is.
/// - Things that look like a host name, IP address or `localhost` (optionally with
///   port and path) get a scheme prepended.
/// - Everything else becomes a DuckDuckGo search.
public enum URLInputParser {
    public static let searchEndpoint = "https://duckduckgo.com/"

    /// Schemes that are loaded verbatim when typed explicitly.
    static let knownSchemes: Set<String> = ["http", "https", "file", "about", "data", "blob", "ftp"]

    public enum Resolution: Equatable {
        case url(URL)
        case search(URL)

        public var url: URL {
            switch self {
            case .url(let url), .search(let url): return url
            }
        }

        public var isSearch: Bool {
            if case .search = self { return true }
            return false
        }
    }

    /// Returns `nil` only for empty / whitespace-only input.
    public static func resolve(_ rawInput: String) -> Resolution? {
        let input = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return nil }

        // Anything containing inner whitespace is a search phrase.
        if input.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            return .search(searchURL(for: input))
        }

        // Explicit scheme, e.g. https://example.com or about:blank.
        if let scheme = explicitScheme(of: input), knownSchemes.contains(scheme),
           let url = URL(string: input) {
            if scheme == "http" || scheme == "https" {
                // Require an actual host for web URLs ("http:foo" is not useful).
                if let host = url.host, !host.isEmpty { return .url(url) }
            } else {
                return .url(url)
            }
        }

        if let hostPart = hostCandidate(of: input), looksLikeHost(hostPart.host) {
            let scheme = prefersPlainHTTP(hostPart.host) ? "http" : "https"
            if let url = URL(string: "\(scheme)://\(input)"), url.host != nil {
                return .url(url)
            }
        }

        return .search(searchURL(for: input))
    }

    /// `https://duckduckgo.com/?q=<percent-encoded query>`
    public static func searchURL(for query: String) -> URL {
        let encoded = percentEncodeQueryValue(query)
        // The string is fully percent-encoded, so this cannot fail.
        return URL(string: "\(searchEndpoint)?q=\(encoded)")!
    }

    /// RFC 3986 unreserved characters pass through; everything else (including
    /// `+`, `&`, `=`, `#`, spaces) is percent-encoded so the query round-trips exactly.
    public static func percentEncodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet()
        allowed.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    // MARK: - Heuristics

    static func explicitScheme(of input: String) -> String? {
        guard let colon = input.firstIndex(of: ":") else { return nil }
        let scheme = input[input.startIndex..<colon]
        guard let first = scheme.first, first.isLetter,
              scheme.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "+" || $0 == "-" || $0 == "." })
        else { return nil }
        let lower = scheme.lowercased()
        // "localhost:8080" or "example.com:80" are host:port, not a scheme.
        let rest = input[input.index(after: colon)...]
        if rest.first?.isNumber == true && !knownSchemes.contains(lower) { return nil }
        if (lower == "localhost" || lower.contains(".")) && !rest.hasPrefix("//") { return nil }
        return lower
    }

    struct HostCandidate {
        var host: String
        var port: Int?
    }

    /// Splits `host[:port][/path][?query][#frag]` and returns the host portion.
    static func hostCandidate(of input: String) -> HostCandidate? {
        var authority = Substring(input)
        if let cut = authority.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
            authority = authority[authority.startIndex..<cut]
        }
        // Strip userinfo.
        if let at = authority.lastIndex(of: "@") {
            authority = authority[authority.index(after: at)...]
        }
        guard !authority.isEmpty else { return nil }

        // Bracketed IPv6 literal.
        if authority.hasPrefix("[") {
            guard let close = authority.firstIndex(of: "]") else { return nil }
            let host = String(authority[authority.index(after: authority.startIndex)..<close])
            let after = authority[authority.index(after: close)...]
            var port: Int?
            if after.hasPrefix(":") {
                guard let p = Int(after.dropFirst()), (1...65535).contains(p) else { return nil }
                port = p
            } else if !after.isEmpty {
                return nil
            }
            return HostCandidate(host: "[" + host + "]", port: port)
        }

        let pieces = authority.split(separator: ":", omittingEmptySubsequences: false)
        switch pieces.count {
        case 1:
            return HostCandidate(host: String(pieces[0]), port: nil)
        case 2:
            guard let p = Int(pieces[1]), (1...65535).contains(p) else { return nil }
            return HostCandidate(host: String(pieces[0]), port: p)
        default:
            return nil
        }
    }

    static func looksLikeHost(_ rawHost: String) -> Bool {
        let host = rawHost.lowercased()
        if host == "localhost" { return true }
        if host.hasPrefix("[") && host.hasSuffix("]") { return host.count > 2 && host.contains(":") }
        if isIPv4(host) { return true }

        var labels = host.split(separator: ".", omittingEmptySubsequences: false)
        if labels.last == "" { labels.removeLast() } // trailing dot: "example.com."
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  label.first != "-", label.last != "-",
                  label.allSatisfy({ ($0.isLetter || $0.isNumber || $0 == "-") && $0.isASCII || (!$0.isASCII && $0.isLetter) })
            else { return false }
        }
        // Top-level domain must start with a letter ("3.14" is a number, not a host).
        guard let tld = labels.last, tld.count >= 2, tld.first?.isLetter == true else { return false }
        return true
    }

    static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isASCII), let v = Int(part) else { return false }
            return (0...255).contains(v)
        }
    }

    /// Local addresses and onion services are typically plain HTTP.
    static func prefersPlainHTTP(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "localhost" || isIPv4(h) || h.hasPrefix("[") || h.hasSuffix(".onion")
            || h.hasSuffix(".local") || h.hasSuffix(".localhost")
    }
}
