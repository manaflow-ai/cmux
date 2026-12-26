import Foundation

/// Compiled, host-indexed representation of a `BrowserURLFilter` rule list.
///
/// Partitions rules into exact-host, subdomain-host, and wildcard-host buckets
/// sorted descending by `BrowserURLFilterRule.Specificity` so matching parses
/// each candidate `URL` at most once and probes O(host labels) dictionary
/// buckets instead of running O(rules) repeated URL parses.
package nonisolated struct BrowserURLFilterIndex: Sendable {
    package nonisolated struct QueryCriterion: Sendable {
        let name: String
        let value: String?
    }

    package nonisolated struct CompiledRule: Sendable {
        let scheme: String?
        let port: Int?
        let path: String
        let query: [QueryCriterion]
        let specificity: BrowserURLFilterRule.Specificity

        init(_ rule: BrowserURLFilterRule) {
            scheme = rule.scheme
            port = rule.port
            path = rule.path
            specificity = rule.specificity
            if rule.query.isEmpty {
                query = []
            } else {
                var parsed: [QueryCriterion] = []
                parsed.reserveCapacity(rule.query.count)
                for wanted in rule.query {
                    let parts = wanted.split(separator: "=", maxSplits: 1)
                    if let first = parts.first {
                        let name = String(first)
                        let value = parts.count > 1 ? String(parts[1]) : nil
                        parsed.append(QueryCriterion(name: name, value: value))
                    }
                }
                query = parsed
            }
        }

        @inline(__always)
        func matches(_ candidate: inout ParsedURL) -> Bool {
            if let scheme, scheme != candidate.scheme { return false }
            if let port, port != candidate.resolvedPort { return false }
            if !path.isEmpty {
                guard candidate.normalizedPath.hasPrefix(path) else { return false }
            }
            if !query.isEmpty {
                let items = candidate.percentEncodedQueryItems
                for criterion in query {
                    guard items.contains(where: { $0.name == criterion.name && (criterion.value == nil || $0.value == criterion.value) }) else {
                        return false
                    }
                }
            }
            return true
        }
    }

    package nonisolated struct ParsedURL {
        let url: URL
        let scheme: String
        private var cachedHost: String?
        private var cachedPort: Int??
        private var cachedPath: String?
        private var cachedQueryItems: [URLQueryItem]?

        init(url: URL, scheme: String) {
            self.url = url
            self.scheme = scheme
        }

        var bareHost: String {
            mutating get {
                if let cachedHost { return cachedHost }
                let host = Self.normalizeHost(url.host(percentEncoded: false) ?? "")
                cachedHost = host
                return host
            }
        }

        var resolvedPort: Int? {
            mutating get {
                if let cachedPort { return cachedPort }
                let value = url.port ?? BrowserURLFilterRule.defaultPort(scheme)
                cachedPort = .some(value)
                return value
            }
        }

        var normalizedPath: String {
            mutating get {
                if let cachedPath { return cachedPath }
                let raw = url.path(percentEncoded: true)
                let value = raw.isEmpty ? "/" : raw
                cachedPath = value
                return value
            }
        }

        var percentEncodedQueryItems: [URLQueryItem] {
            mutating get {
                if let cachedQueryItems { return cachedQueryItems }
                let value = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedQueryItems ?? []
                cachedQueryItems = value
                return value
            }
        }

        static func normalizeHost(_ raw: String) -> String {
            guard !raw.isEmpty else { return "" }
            var host = raw.lowercased()
            while host.hasSuffix(".") { host.removeLast() }
            if host.hasPrefix("[") && host.hasSuffix("]") {
                host = String(host.dropFirst().dropLast())
            }
            return host
        }
    }

    let exactByHost: [String: [CompiledRule]]
    let subdomainByHost: [String: [CompiledRule]]
    let wildcardHostRules: [CompiledRule]
    let hasHostRules: Bool

    init(_ rules: [BrowserURLFilterRule]) {
        var exact: [String: [CompiledRule]] = [:]
        var subdomain: [String: [CompiledRule]] = [:]
        var wildcard: [CompiledRule] = []

        for rule in rules {
            let compiled = CompiledRule(rule)
            if rule.host.isEmpty {
                wildcard.append(compiled)
            } else {
                let bare = rule.host.hasPrefix("[") && rule.host.hasSuffix("]")
                    ? String(rule.host.dropFirst().dropLast())
                    : rule.host
                if rule.matchesSubdomains {
                    subdomain[bare, default: []].append(compiled)
                } else {
                    exact[bare, default: []].append(compiled)
                }
            }
        }

        for key in exact.keys {
            exact[key]?.sort { $0.specificity > $1.specificity }
        }
        for key in subdomain.keys {
            subdomain[key]?.sort { $0.specificity > $1.specificity }
        }
        wildcard.sort { $0.specificity > $1.specificity }

        exactByHost = exact
        subdomainByHost = subdomain
        wildcardHostRules = wildcard
        hasHostRules = !exact.isEmpty || !subdomain.isEmpty
    }

    /// Returns the maximum specificity of any matching rule, or nil if no rule matches.
    func maxSpecificity(for candidate: inout ParsedURL) -> BrowserURLFilterRule.Specificity? {
        var best: BrowserURLFilterRule.Specificity?

        if hasHostRules {
            let host = candidate.bareHost
            if let bucket = exactByHost[host] {
                checkBucket(bucket, candidate: &candidate, best: &best)
            }
            if !subdomainByHost.isEmpty {
                checkSubdomainBuckets(host: host, candidate: &candidate, best: &best)
            }
        }

        if !wildcardHostRules.isEmpty {
            checkBucket(wildcardHostRules, candidate: &candidate, best: &best)
        }
        return best
    }

    /// Returns true as soon as any matching rule has specificity >= `threshold`.
    func hasMatch(atLeast threshold: BrowserURLFilterRule.Specificity, for candidate: inout ParsedURL) -> Bool {
        if hasHostRules {
            let host = candidate.bareHost
            if let bucket = exactByHost[host],
               bucketMatches(bucket, atLeast: threshold, candidate: &candidate) {
                return true
            }
            if !subdomainByHost.isEmpty,
               subdomainBucketsMatch(host: host, atLeast: threshold, candidate: &candidate) {
                return true
            }
        }

        if !wildcardHostRules.isEmpty,
           bucketMatches(wildcardHostRules, atLeast: threshold, candidate: &candidate) {
            return true
        }
        return false
    }

    private func checkBucket(
        _ bucket: [CompiledRule],
        candidate: inout ParsedURL,
        best: inout BrowserURLFilterRule.Specificity?
    ) {
        if let currentBest = best, let first = bucket.first, first.specificity <= currentBest {
            return
        }
        for rule in bucket {
            if let currentBest = best, rule.specificity <= currentBest {
                break
            }
            if rule.matches(&candidate) {
                best = rule.specificity
                break
            }
        }
    }

    private func bucketMatches(
        _ bucket: [CompiledRule],
        atLeast threshold: BrowserURLFilterRule.Specificity,
        candidate: inout ParsedURL
    ) -> Bool {
        guard let first = bucket.first, first.specificity >= threshold else { return false }
        for rule in bucket {
            if rule.specificity < threshold { break }
            if rule.matches(&candidate) { return true }
        }
        return false
    }

    private func checkSubdomainBuckets(
        host: String,
        candidate: inout ParsedURL,
        best: inout BrowserURLFilterRule.Specificity?
    ) {
        if let bucket = subdomainByHost[host] {
            checkBucket(bucket, candidate: &candidate, best: &best)
        }
        guard !host.isEmpty else { return }
        let utf8 = host.utf8
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end {
            if utf8[idx] == 0x2E { // '.'
                let next = utf8.index(after: idx)
                if next < end {
                    let suffix = String(host[next..<end])
                    if let bucket = subdomainByHost[suffix] {
                        checkBucket(bucket, candidate: &candidate, best: &best)
                    }
                }
            }
            utf8.formIndex(after: &idx)
        }
    }

    private func subdomainBucketsMatch(
        host: String,
        atLeast threshold: BrowserURLFilterRule.Specificity,
        candidate: inout ParsedURL
    ) -> Bool {
        if let bucket = subdomainByHost[host],
           bucketMatches(bucket, atLeast: threshold, candidate: &candidate) {
            return true
        }
        guard !host.isEmpty else { return false }
        let utf8 = host.utf8
        var idx = utf8.startIndex
        let end = utf8.endIndex
        while idx < end {
            if utf8[idx] == 0x2E { // '.'
                let next = utf8.index(after: idx)
                if next < end {
                    let suffix = String(host[next..<end])
                    if let bucket = subdomainByHost[suffix],
                       bucketMatches(bucket, atLeast: threshold, candidate: &candidate) {
                        return true
                    }
                }
            }
            utf8.formIndex(after: &idx)
        }
        return false
    }
}
