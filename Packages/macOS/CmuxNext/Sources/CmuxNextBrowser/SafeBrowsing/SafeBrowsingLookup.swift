import CmuxEgress
public import Foundation

/// A server that finds full hashes by prefix. Production uses
/// `SafeBrowsingHTTPBackend`; tests pass a fake.
public nonisolated protocol SafeBrowsingBackend: Sendable {
    func search(prefixes: [Data]) async throws -> SafeBrowsingSearchResult
}

/// Where lookups go and with which key. Never in the source tree: the
/// release build writes the key into Info.plist (`CMUXSafeBrowsingAPIKey`)
/// from the team's secret store, and a developer sets
/// `CMUX_SAFE_BROWSING_API_KEY`. `CMUX_SAFE_BROWSING_ENDPOINT` (or
/// `CMUXSafeBrowsingEndpoint`) points at a relay that holds the key itself,
/// or at a test server; the key is then optional.
public nonisolated struct SafeBrowsingConfiguration: Hashable, Sendable {
    public enum API: String, Hashable, Sendable {
        /// Google Safe Browsing API v5, `GET /v5/hashes:search`.
        case safeBrowsingV5 = "v5"
        /// Google Web Risk API v1, `GET /v1/hashes:search` (one prefix per
        /// request), the API Google licenses for commercial products.
        case webRisk = "webrisk"

        var defaultEndpoint: URL {
            switch self {
            case .safeBrowsingV5: URL(string: "https://safebrowsing.googleapis.com") ?? URL(filePath: "/")
            case .webRisk: URL(string: "https://webrisk.googleapis.com") ?? URL(filePath: "/")
            }
        }
    }

    public var api: API
    public var endpoint: URL
    public var apiKey: String?

    public init(api: API, endpoint: URL? = nil, apiKey: String?) {
        self.api = api
        self.endpoint = endpoint ?? api.defaultEndpoint
        self.apiKey = apiKey.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// The build's configuration; nil when it has neither a key nor its own
    /// endpoint (lookups are then off and the setting says so).
    public static func resolve(environment: [String: String] = ProcessInfo.processInfo.environment,
                               info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> SafeBrowsingConfiguration? {
        func value(_ env: String, _ plist: String) -> String? {
            let found = environment[env] ?? info[plist] as? String
            return found.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        }
        let api = value("CMUX_SAFE_BROWSING_API", "CMUXSafeBrowsingAPI").flatMap(API.init(rawValue:)) ?? .safeBrowsingV5
        let endpoint = value("CMUX_SAFE_BROWSING_ENDPOINT", "CMUXSafeBrowsingEndpoint").flatMap(URL.init(string:))
        let key = value("CMUX_SAFE_BROWSING_API_KEY", "CMUXSafeBrowsingAPIKey")
        guard key != nil || endpoint != nil else { return nil }
        return SafeBrowsingConfiguration(api: api, endpoint: endpoint, apiKey: key)
    }
}

/// `hashes:search` over HTTPS. Sends only 4-byte hash prefixes (never a URL),
/// with no cookies and no cache. Unknown threat types and attributes are
/// dropped, as the API requires; `CANARY` matches are never enforced.
public nonisolated struct SafeBrowsingHTTPBackend: SafeBrowsingBackend {
    public let configuration: SafeBrowsingConfiguration
    private let fetch: @Sendable (URLRequest) async throws -> (Data, URLResponse)

    public init(configuration: SafeBrowsingConfiguration,
                fetch: (@Sendable (URLRequest) async throws -> (Data, URLResponse))? = nil) {
        self.configuration = configuration
        self.fetch = fetch ?? { request in
            CmuxEgress.allowNamed(request.url)  // the build's Safe Browsing endpoint (a relay or a test server)
            return try await Self.session.data(for: request)
        }
    }

    private static let session = CmuxEgress.session(site: "CmuxNextBrowser.SafeBrowsing", configuration: {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 5
        return configuration
    }())

    public func search(prefixes: [Data]) async throws -> SafeBrowsingSearchResult {
        switch configuration.api {
        case .safeBrowsingV5:
            let data = try await get(path: "/v5/hashes:search", items: prefixes.map { URLQueryItem(name: "hashPrefixes", value: $0.base64EncodedString()) })
            return try Self.decodeV5(data)
        case .webRisk:
            // Web Risk takes one prefix per request.
            var matches: [SafeBrowsingMatch] = []
            var duration = Duration.seconds(24 * 60 * 60)
            try await withThrowingTaskGroup(of: SafeBrowsingSearchResult.self) { group in
                for prefix in prefixes {
                    group.addTask {
                        let items = [URLQueryItem(name: "hashPrefix", value: prefix.base64EncodedString())]
                            + SafeBrowsingThreat.webRiskTypes.map { URLQueryItem(name: "threatTypes", value: $0) }
                        return try Self.decodeWebRisk(try await get(path: "/v1/hashes:search", items: items), now: Date())
                    }
                }
                for try await result in group {
                    matches += result.matches
                    duration = min(duration, result.cacheDuration)
                }
            }
            return SafeBrowsingSearchResult(matches: matches, cacheDuration: duration)
        }
    }

    private func get(path: String, items: [URLQueryItem]) async throws -> Data {
        guard let scheme = configuration.endpoint.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              var components = URLComponents(url: configuration.endpoint.appending(path: path), resolvingAgainstBaseURL: false)
        else { throw URLError(.badURL) }
        var query = items
        if let key = configuration.apiKey { query.append(URLQueryItem(name: "key", value: key)) }
        components.queryItems = query
        // Base64 `+` and `/` must reach the server as themselves, not as a space.
        components.percentEncodedQuery = components.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B").replacingOccurrences(of: "/", with: "%2F")
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        let (data, response) = try await fetch(request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return data
    }

    // MARK: - Wire formats

    /// v5 `SearchHashesResponse`: `{"fullHashes": [{"fullHash", "fullHashDetails":
    /// [{"threatType", "attributes"}]}], "cacheDuration": "300s"}`.
    static func decodeV5(_ data: Data) throws -> SafeBrowsingSearchResult {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.cannotParseResponse) }
        var matches: [SafeBrowsingMatch] = []
        for entry in root["fullHashes"] as? [[String: Any]] ?? [] {
            guard let encoded = entry["fullHash"] as? String, let hash = Data(base64Encoded: encoded), hash.count == 32 else { continue }
            var topLevelThreats = Set<SafeBrowsingThreat>()
            var frameOnlyThreats = Set<SafeBrowsingThreat>()
            for detail in entry["fullHashDetails"] as? [[String: Any]] ?? [] {
                guard let type = (detail["threatType"] as? String).flatMap(SafeBrowsingThreat.init(rawValue:)) else { continue }
                let attributes = detail["attributes"] as? [String] ?? []
                // A detail with an attribute this client does not know is dropped whole.
                guard attributes.allSatisfy({ ["CANARY", "FRAME_ONLY"].contains($0) }) else { continue }
                if attributes.contains("CANARY") { continue }
                if attributes.contains("FRAME_ONLY") {
                    frameOnlyThreats.insert(type)
                } else {
                    topLevelThreats.insert(type)
                }
            }
            if !topLevelThreats.isEmpty {
                matches.append(SafeBrowsingMatch(fullHash: hash, threats: topLevelThreats, frameOnly: false))
            }
            if !frameOnlyThreats.isEmpty {
                matches.append(SafeBrowsingMatch(fullHash: hash, threats: frameOnlyThreats, frameOnly: true))
            }
        }
        let duration = (root["cacheDuration"] as? String).flatMap(Self.duration) ?? .seconds(300)
        return SafeBrowsingSearchResult(matches: matches, cacheDuration: duration)
    }

    /// Web Risk `SearchHashesResponse`: `{"threats": [{"threatTypes", "hash",
    /// "expireTime"}], "negativeExpireTime"}`.
    static func decodeWebRisk(_ data: Data, now: Date) throws -> SafeBrowsingSearchResult {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw URLError(.cannotParseResponse) }
        let parse = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let plain = Date.ISO8601FormatStyle()
        func date(_ text: Any?) -> Date? {
            guard let string = text as? String else { return nil }
            return (try? parse.parse(string)) ?? (try? plain.parse(string))
        }
        var matches: [SafeBrowsingMatch] = []
        var expiry = date(root["negativeExpireTime"]) ?? now.addingTimeInterval(300)
        for entry in root["threats"] as? [[String: Any]] ?? [] {
            guard let encoded = entry["hash"] as? String, let hash = Data(base64Encoded: encoded), hash.count == 32 else { continue }
            let threats = Set((entry["threatTypes"] as? [String] ?? []).compactMap { SafeBrowsingThreat(webRisk: $0) })
            if let until = date(entry["expireTime"]) { expiry = min(expiry, until) }
            if !threats.isEmpty { matches.append(SafeBrowsingMatch(fullHash: hash, threats: threats)) }
        }
        let rawSeconds = expiry.timeIntervalSince(now)
        let seconds = rawSeconds.isFinite ? min(max(0, rawSeconds), 86_400) : 0
        return SafeBrowsingSearchResult(matches: matches, cacheDuration: .milliseconds(Int64(seconds * 1000)))
    }

    /// A protobuf JSON `Duration` (`"3.5s"`).
    static func duration(_ text: String) -> Duration? {
        guard text.hasSuffix("s"), let seconds = Double(text.dropLast()), seconds.isFinite, seconds >= 0 else { return nil }
        return .milliseconds(Int64(min(seconds, 86_400) * 1000))
    }
}
