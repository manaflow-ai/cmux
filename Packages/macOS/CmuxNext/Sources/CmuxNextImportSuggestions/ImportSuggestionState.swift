public import CmuxNextBrowserImport
import CmuxNextCompat
public import Foundation

/// A card the Chief (or another agent) raised because it noticed a gap: a
/// browser pane hit a sign-in page for a site another browser is signed
/// into, so the card offers that site's cookies. Nothing is read until the
/// person clicks Import on the card.
public nonisolated struct ImportRequest: Codable, Sendable, Hashable, Identifiable {
    public var browser: ImportBrowser
    /// The site's host (`github.com`), already checked by ``site(_:)``.
    public var site: String
    /// What the agent said it needs, shown on the card.
    public var reason: String
    public var requestedAt: Date
    /// Who raised it, an `ActionOrigin` raw value (`mcp`, `cli`, `user`); nil for a request kept
    /// before this was recorded, which counts as an agent's. Import runs as this caller, so an
    /// agent's request always passes the cookie consent panel, whoever presses the button.
    public var raisedBy: String?
    /// The raising agent's chat (`caller.agent_session`), its own claim: the consent panel names it.
    public var agentSession: String?
    /// The raising terminal (`caller.terminal_id`), its own claim, when no chat named itself.
    public var terminal: String?

    public var id: String { "request.cookies.\(browser.rawValue).\(site)" }

    public init(browser: ImportBrowser, site: String, reason: String, requestedAt: Date, raisedBy: String? = nil,
                agentSession: String? = nil, terminal: String? = nil) {
        self.browser = browser
        self.site = site
        self.reason = String(reason.trimmingCharacters(in: .whitespacesAndNewlines).prefix(Self.maximumReasonLength))
        self.requestedAt = requestedAt
        self.raisedBy = raisedBy
        self.agentSession = agentSession
        self.terminal = terminal
    }

    public static let maximumReasonLength = 280

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || (byte >= 0x09 && byte <= 0x0D)
    }

    @inline(__always)
    private static func isCountrySecondLevel(_ buf: UnsafeBufferPointer<UInt8>, count: Int) -> Bool {
        switch count {
        case 2:
            let word = (UInt16(buf[0]) << 8) | UInt16(buf[1])
            switch word {
            case 0x6163, 0x636F, 0x676F, 0x6776, 0x6D65, 0x6E65, 0x6F72: return true
            default: return false
            }
        case 3:
            let word = (UInt32(buf[0]) << 16) | (UInt32(buf[1]) << 8) | UInt32(buf[2])
            switch word {
            case 0x636F6D, 0x656475, 0x676F62, 0x676F76, 0x6C7464, 0x6D696C,
                 0x6E6574, 0x6E6873, 0x6E6963, 0x6E6F6D, 0x6F7267, 0x706C63,
                 0x736368, 0x62697A: return true
            default: return false
            }
        case 4:
            return buf[0] == 0x69 && buf[1] == 0x6E && buf[2] == 0x66 && buf[3] == 0x6F
        default:
            return false
        }
    }

    /// A site an agent may name: a host of letters, digits, dots and dashes
    /// with at least one dot (a URL's host is taken from it), lowercased; nil otherwise.
    /// A public suffix (`co.uk`, `github.io`) or an IP address is refused: the import keeps every
    /// cookie of the site and its subdomains, so `co.uk` would bring every UK site's sign-ins.
    public static func site(_ text: String) -> String? {
        var fastHost: String?? = nil
        text.utf8.withContiguousStorageIfAvailable { buf in
            var start = 0
            var end = buf.count
            while start < end {
                let byte = buf[start]
                if byte >= 0x80 { fastHost = nil; return }
                if !isASCIIWhitespace(byte) { break }
                start += 1
            }
            while end > start {
                let byte = buf[end - 1]
                if byte >= 0x80 { fastHost = nil; return }
                if !isASCIIWhitespace(byte) { break }
                end -= 1
            }
            if start == end { fastHost = .some(nil); return }
            if end - start >= 3 {
                var i = start
                while i + 2 < end {
                    if buf[i] == 0x3A && buf[i + 1] == 0x2F && buf[i + 2] == 0x2F {
                        fastHost = nil
                        return
                    }
                    i += 1
                }
            }
            if buf[start] == 0x2E { start += 1 }
            let len = end - start
            guard len > 0, len <= 253 else { fastHost = .some(nil); return }
            if buf[start] == 0x2D || buf[end - 1] == 0x2E { fastHost = .some(nil); return }
            var hasUpper = false
            var dotCount = 0
            var prevDot = false
            for idx in start..<end {
                let byte = buf[idx]
                if byte >= 0x41 && byte <= 0x5A {
                    hasUpper = true
                    prevDot = false
                } else if (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D {
                    prevDot = false
                } else if byte == 0x2E {
                    if prevDot { fastHost = .some(nil); return }
                    prevDot = true
                    dotCount += 1
                } else {
                    fastHost = .some(nil)
                    return
                }
            }
            guard dotCount > 0 else { fastHost = .some(nil); return }
            let result: String
            if !hasUpper && start == 0 && end == buf.count {
                result = text
            } else if !hasUpper {
                result = String(decoding: buf[start..<end], as: UTF8.self)
            } else {
                var lower: [UInt8] = []
                lower.reserveCapacity(len)
                for idx in start..<end {
                    let byte = buf[idx]
                    lower.append((byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte)
                }
                result = String(decoding: lower, as: UTF8.self)
            }
            fastHost = .some(isPublicSuffix(result) ? nil : result)
        }
        if let resolved = fastHost { return resolved }
        var host = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.contains("://"), let parsed = URL(string: host)?.host { host = parsed }
        if host.hasPrefix(".") { host.removeFirst() }
        guard !host.isEmpty, host.utf8.count <= 253 else { return nil }
        var dotCount = 0
        var prevDot = false
        var isFirst = true
        var lastByte: UInt8 = 0
        for byte in host.utf8 {
            if isFirst {
                if byte == 0x2D { return nil }
                isFirst = false
            }
            if (byte >= 0x61 && byte <= 0x7A) || (byte >= 0x30 && byte <= 0x39) || byte == 0x2D {
                prevDot = false
            } else if byte == 0x2E {
                if prevDot { return nil }
                prevDot = true
                dotCount += 1
            } else {
                return nil
            }
            lastByte = byte
        }
        guard dotCount > 0, lastByte != 0x2E, !isPublicSuffix(host) else { return nil }
        return host
    }

    /// Whether `host` (lowercased, at least two labels) is a suffix many owners register under
    /// rather than one site: an IP address, a country's second level (`co.uk`, `com.au`, `ne.jp`),
    /// or a shared hosting domain (`github.io`). A short built-in list, not the whole Public Suffix
    /// List; the consent panel still shows the person the site before anything is read.
    static func isPublicSuffix(_ host: String) -> Bool {
        var fastResult: Bool? = nil
        host.utf8.withContiguousStorageIfAvailable { buf in
            let count = buf.count
            if count == 0 { fastResult = true; return }
            var dotCount = 0
            var firstDot = -1
            var lastDot = -1
            for index in 0..<count {
                let byte = buf[index]
                if byte >= 0x80 { fastResult = nil; return }
                if byte == 0x2E {
                    if firstDot < 0 { firstDot = index }
                    lastDot = index
                    dotCount += 1
                }
            }
            let lastStart = lastDot + 1
            var allDigits = true
            for index in lastStart..<count {
                let byte = buf[index]
                if byte < 0x30 || byte > 0x39 { allDigits = false; break }
            }
            // An all-digit last label is an IPv4 address, never a site.
            if allDigits { fastResult = true; return }
            if dotCount == 1 {
                if (count - lastStart) == 2 && isCountrySecondLevel(buf, count: firstDot) {
                    fastResult = true
                    return
                }
                if count >= 7 && count <= 17 && sharedHostingSuffixes.contains(host) {
                    fastResult = true
                    return
                }
            }
            fastResult = false
        }
        if let resolved = fastResult { return resolved }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard let last = labels.last else { return true }
        // An all-digit last label is an IPv4 address, never a site.
        if last.allSatisfy(\.isNumber) { return true }
        if labels.count == 2, last.count == 2, countrySecondLevels.contains(String(labels[0])) { return true }
        return sharedHostingSuffixes.contains(host)
    }

    /// Second-level labels countries register sites under (`co.uk`, `com.au`, `ac.jp`, `gov.br`).
    static let countrySecondLevels: Set<String> = [
        "ac", "co", "com", "edu", "go", "gob", "gov", "gv", "ltd", "me", "mil", "ne", "net", "nhs", "nic", "nom", "or", "org", "plc",
        "sch", "info", "biz",
    ]

    /// Domains whose every subdomain belongs to a different owner (the Public Suffix List's private section).
    static let sharedHostingSuffixes: Set<String> = [
        "amazonaws.com", "appspot.com", "azurewebsites.net", "blogspot.com", "cloudfront.net", "firebaseapp.com", "fly.dev",
        "github.io", "gitlab.io", "glitch.me", "herokuapp.com", "myshopify.com", "netlify.app", "ngrok-free.app", "ngrok.io",
        "onrender.com", "pages.dev", "repl.co", "vercel.app", "web.app", "workers.dev",
    ]
}

/// What the person told the cards, kept per Mac: dismissed cards (with the
/// fingerprint they had, so a card comes back only when something new
/// appears) and the open Chief requests.
public nonisolated struct ImportSuggestionState: Codable, Sendable, Equatable {
    /// Card id to the fingerprint it had when dismissed.
    public var dismissed: [String: String] = [:]
    public var requests: [ImportRequest] = []

    /// The most open requests kept; an older one goes when a new one comes.
    public static let maximumRequests = 6
    /// A request nobody answered goes after a day.
    public static let requestLifetime: TimeInterval = 24 * 3600

    public init() {}

    /// Dismissed while nothing new appeared: the same source and access, and every profile and
    /// kind it holds now was there when the person dismissed it (fewer is still dismissed).
    public func hides(_ finding: ImportFinding) -> Bool {
        guard let stored = dismissed[finding.id] else { return false }
        let fingerprint = finding.fingerprint
        if stored == fingerprint { return stored.utf8.contains(0x7C) }
        var fastResult: Bool? = nil
        stored.utf8.withContiguousStorageIfAvailable { sBuf in
            fingerprint.utf8.withContiguousStorageIfAvailable { nBuf in
                guard let sBase = sBuf.baseAddress, let nBase = nBuf.baseAddress else { return }
                let sLen = sBuf.count
                let nLen = nBuf.count
                var s1 = 0
                while s1 < sLen && sBuf[s1] != 0x7C { s1 += 1 }
                guard s1 < sLen else { fastResult = false; return }
                var n1 = 0
                while n1 < nLen && nBuf[n1] != 0x7C { n1 += 1 }
                guard n1 < nLen, s1 == n1 else { fastResult = false; return }
                if s1 > 0 && memcmp(sBase, nBase, s1) != 0 { fastResult = false; return }
                let s2Start = s1 + 1
                let n2Start = n1 + 1
                var s2 = s2Start
                while s2 < sLen && sBuf[s2] != 0x7C { s2 += 1 }
                var n2 = n2Start
                while n2 < nLen && nBuf[n2] != 0x7C { n2 += 1 }
                let s2Len = s2 - s2Start
                let n2Len = n2 - n2Start
                guard s2Len == n2Len else { fastResult = false; return }
                if s2Len > 0 && memcmp(sBase.advanced(by: s2Start), nBase.advanced(by: n2Start), s2Len) != 0 {
                    fastResult = false
                    return
                }
                if n2 == nLen { fastResult = true; return }
                if s2 == sLen { fastResult = false; return }
                var nPos = n2 + 1
                let sRestStart = s2 + 1
                while nPos <= nLen {
                    var nEnd = nPos
                    while nEnd < nLen && nBuf[nEnd] != 0x7C { nEnd += 1 }
                    let tokLen = nEnd - nPos
                    var found = false
                    var sPos = sRestStart
                    while sPos <= sLen {
                        var sEnd = sPos
                        while sEnd < sLen && sBuf[sEnd] != 0x7C { sEnd += 1 }
                        if sEnd - sPos == tokLen
                            && (tokLen == 0 || memcmp(sBase.advanced(by: sPos), nBase.advanced(by: nPos), tokLen) == 0) {
                            found = true
                            break
                        }
                        sPos = sEnd + 1
                    }
                    if !found { fastResult = false; return }
                    nPos = nEnd + 1
                }
                fastResult = true
            }
        }
        if let resolved = fastResult { return resolved }
        let then = stored.split(separator: "|", omittingEmptySubsequences: false)
        let now = fingerprint.split(separator: "|", omittingEmptySubsequences: false)
        guard then.count >= 2, now.count >= 2, then.prefix(2) == now.prefix(2) else { return false }
        return Set(now.dropFirst(2)).isSubset(of: Set(then.dropFirst(2)))
    }

    public mutating func dismiss(_ finding: ImportFinding) { dismissed[finding.id] = finding.fingerprint }

    /// Shows a dismissed card again (Settings › Import's Show Again).
    public mutating func restore(_ id: String) { dismissed[id] = nil }

    /// Adds or refreshes a request (the same browser and site once).
    public mutating func raise(_ request: ImportRequest) {
        requests.removeAll { $0.id == request.id }
        requests.insert(request, at: 0)
        if requests.count > Self.maximumRequests { requests.removeLast(requests.count - Self.maximumRequests) }
    }

    public mutating func drop(request id: String) { requests.removeAll { $0.id == id } }

    /// Drops requests past their lifetime.
    public mutating func expire(now: Date) {
        requests.removeAll { now.timeIntervalSince($0.requestedAt) > Self.requestLifetime }
    }

    public static let defaultsKey = "importSuggestions.state"

    public static func load(from defaults: UserDefaults) -> ImportSuggestionState {
        guard let data = defaults.data(forKey: defaultsKey),
              let state = try? JSONCoders.decodeMillisecondsSince1970(ImportSuggestionState.self, from: data) else { return ImportSuggestionState() }
        return state
    }

    public func save(to defaults: UserDefaults) {
        if let data = try? JSONCoders.encodeMillisecondsSince1970Sorted(self) { defaults.set(data, forKey: Self.defaultsKey) }
    }
}
