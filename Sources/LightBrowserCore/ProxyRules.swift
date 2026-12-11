import Foundation

/// Global routing mode, FoxyProxy-style.
public enum ProxyMode: String, CaseIterable, Codable, Sendable {
    /// Never use the upstream proxy.
    case direct
    /// Send every request through the upstream proxy.
    case forceProxy
    /// Use the upstream proxy only for hosts matching a rule.
    case autoRoute

    public var displayName: String {
        switch self {
        case .direct: return "Direct (No Proxy)"
        case .forceProxy: return "Force Proxy (All Traffic)"
        case .autoRoute: return "Auto-Route (Match Patterns)"
        }
    }

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let mode = ProxyMode(lenient: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Unknown proxy mode '\(raw)'"))
        }
        self = mode
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(rawValue)
    }

    /// Accepts friendly aliases in hand-edited config files.
    public init?(lenient raw: String) {
        switch raw.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "") {
        case "direct", "none", "off", "noproxy": self = .direct
        case "forceproxy", "force", "proxy", "all", "proxyall": self = .forceProxy
        case "autoroute", "auto", "pattern", "patterns", "rules", "pac": self = .autoRoute
        default: return nil
        }
    }
}

/// What a matching rule does with the request.
public enum RuleAction: String, CaseIterable, Codable, Sendable {
    case proxy
    case direct
}

/// How a rule's pattern is interpreted.
public enum PatternKind: String, CaseIterable, Codable, Sendable {
    /// `*` matches any run of characters (dots included), `?` matches one character.
    case wildcard
    /// An ICU regular expression, matched case-insensitively against the host.
    case regex
}

public struct ProxyRule: Identifiable, Equatable, Codable, Sendable {
    public var id: UUID
    public var pattern: String
    public var kind: PatternKind
    public var action: RuleAction
    public var enabled: Bool

    public init(id: UUID = UUID(), pattern: String, kind: PatternKind = .wildcard,
                action: RuleAction = .proxy, enabled: Bool = true) {
        self.id = id
        self.pattern = pattern
        self.kind = kind
        self.action = action
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case pattern, kind, action, enabled
        case type // alias for kind
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = UUID()
        pattern = try c.decode(String.self, forKey: .pattern)
        let explicitKind = try c.decodeIfPresent(PatternKind.self, forKey: .kind)
            ?? c.decodeIfPresent(PatternKind.self, forKey: .type)
        action = try c.decodeIfPresent(RuleAction.self, forKey: .action) ?? .proxy
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        if let explicitKind {
            kind = explicitKind
        } else if pattern.count > 2, pattern.hasPrefix("/"), pattern.hasSuffix("/") {
            // "/regex/" shorthand.
            kind = .regex
            pattern = String(pattern.dropFirst().dropLast())
        } else {
            kind = .wildcard
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pattern, forKey: .pattern)
        try c.encode(kind, forKey: .kind)
        try c.encode(action, forKey: .action)
        try c.encode(enabled, forKey: .enabled)
    }

    /// A human readable problem with this rule, if any (e.g. an invalid regex).
    public var validationError: String? {
        if pattern.trimmingCharacters(in: .whitespaces).isEmpty { return "Empty pattern" }
        if kind == .regex {
            do { _ = try NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) } catch {
                return "Invalid regular expression"
            }
        }
        return nil
    }
}

/// Compiled, immutable rule set. Thread-safe to share once built.
public struct RuleMatcher: @unchecked Sendable {
    private enum Compiled {
        case wildcard([Character], alsoBare: [Character]?)
        case regex(NSRegularExpression)
        case never
    }

    private let rules: [(ProxyRule, Compiled)]

    public init(rules: [ProxyRule]) {
        self.rules = rules.filter(\.enabled).map { rule in (rule, RuleMatcher.compile(rule)) }
    }

    /// First enabled rule matching `host`, in list order.
    public func firstMatch(host rawHost: String) -> ProxyRule? {
        let host = RuleMatcher.normalizeHost(rawHost)
        guard !host.isEmpty else { return nil }
        let hostChars = Array(host)
        for (rule, compiled) in rules {
            switch compiled {
            case .never:
                continue
            case let .wildcard(pattern, alsoBare):
                if RuleMatcher.globMatch(pattern, hostChars) { return rule }
                if let bare = alsoBare, bare == hostChars { return rule }
            case let .regex(regex):
                let range = NSRange(host.startIndex..<host.endIndex, in: host)
                if regex.firstMatch(in: host, options: [], range: range) != nil { return rule }
            }
        }
        return nil
    }

    public func matches(host: String) -> Bool { firstMatch(host: host) != nil }

    // MARK: Helpers

    /// Lowercases, strips IPv6 brackets and a trailing dot.
    public static func normalizeHost(_ host: String) -> String {
        var h = host.trimmingCharacters(in: .whitespaces).lowercased()
        if h.hasPrefix("[") && h.hasSuffix("]") { h = String(h.dropFirst().dropLast()) }
        while h.hasSuffix(".") { h.removeLast() }
        return h
    }

    /// Reduces a wildcard pattern to its host part: drops any `scheme://` and `/path`.
    static func normalizeWildcard(_ pattern: String) -> String {
        var p = pattern.trimmingCharacters(in: .whitespaces).lowercased()
        if let r = p.range(of: "://") { p = String(p[r.upperBound...]) }
        if let slash = p.firstIndex(of: "/") { p = String(p[..<slash]) }
        while p.hasSuffix(".") { p.removeLast() }
        return p
    }

    private static func compile(_ rule: ProxyRule) -> Compiled {
        switch rule.kind {
        case .wildcard:
            let p = normalizeWildcard(rule.pattern)
            guard !p.isEmpty else { return .never }
            // "*.example.com" also matches the bare "example.com".
            var bare: [Character]?
            if p.hasPrefix("*."), !p.dropFirst(2).contains("*"), !p.dropFirst(2).contains("?") {
                bare = Array(p.dropFirst(2))
            }
            return .wildcard(Array(p), alsoBare: bare)
        case .regex:
            guard let re = try? NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive]) else {
                return .never
            }
            return .regex(re)
        }
    }

    /// Iterative glob matcher with single-star backtracking: O(n*m) worst case, no recursion.
    static func globMatch(_ pattern: [Character], _ text: [Character]) -> Bool {
        var p = 0, t = 0
        var starP = -1, starT = 0
        while t < text.count {
            if p < pattern.count && (pattern[p] == "?" || pattern[p] == text[t]) {
                p += 1; t += 1
            } else if p < pattern.count && pattern[p] == "*" {
                starP = p; starT = t; p += 1
            } else if starP != -1 {
                p = starP + 1; starT += 1; t = starT
            } else {
                return false
            }
        }
        while p < pattern.count && pattern[p] == "*" { p += 1 }
        return p == pattern.count
    }
}

/// The routing decision for a single host.
public enum RouteDecision: Equatable, Sendable {
    case direct
    case proxy
}

/// Combines the global mode with the rule set.
public struct ProxyRouter: Sendable {
    public let mode: ProxyMode
    public let matcher: RuleMatcher

    public init(mode: ProxyMode, rules: [ProxyRule]) {
        self.mode = mode
        self.matcher = RuleMatcher(rules: rules)
    }

    public func decision(for host: String) -> RouteDecision {
        switch mode {
        case .direct:
            return .direct
        case .forceProxy:
            return .proxy
        case .autoRoute:
            guard let rule = matcher.firstMatch(host: host) else { return .direct }
            return rule.action == .proxy ? .proxy : .direct
        }
    }
}
