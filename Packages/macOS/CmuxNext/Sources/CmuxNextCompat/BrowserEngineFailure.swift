public import Foundation

/// A browser failure no crash report recorded: a page's renderer process
/// ended (the sad tab, "Aw, Snap!"), a main-frame load failed (Chromium's
/// net error page or interstitial), or a helper process with no tab of its
/// own (extension, GPU, utility) ended and Chromium restarted it.
///
/// Holds no page content: the page address is reduced to its scheme and
/// host (``site``), never a path, query or fragment. Crash reporting sends
/// it (`BrowserFailureReporter` in `CmuxNextCrashReporting`). The browser
/// makes it (`BrowserEngineFailure.rendererTerminated` in
/// `CmuxNextBrowserCore`, ``loadFailed(code:name:url:interstitial:versions:)``);
/// it lives here, below both, so neither depends on the other.
///
/// ```swift
/// let failure = BrowserEngineFailure.loadFailed(code: -105, name: "net::ERR_NAME_NOT_RESOLVED",
///                                               url: URL(string: "https://example.com/a?b"), interstitial: false)
/// failure.codeName  // "ERR_NAME_NOT_RESOLVED"
/// failure.site      // "https://example.com"
/// ```
public nonisolated struct BrowserEngineFailure: Hashable, Sendable {
    /// What failed.
    public enum Kind: String, Hashable, Sendable {
        /// The page's renderer process ended while the page was open.
        case rendererTerminated = "renderer_terminated"
        /// The main frame's load failed (a net error or an interstitial).
        case loadFailed = "load_failed"
        /// A Chromium helper process with no tab of its own (an extension
        /// renderer, the GPU process, a utility process such as the network
        /// service) ended abnormally. Chromium restarts it, so no sad tab
        /// shows it; a crash loop here shows as broken extensions or pages.
        case helperEnded = "helper_ended"
    }

    /// Chromium's net error ERR_ABORTED: a cancelled load (Stop, a replacing
    /// navigation, a download), not a failure.
    public static let abortedNetError = -3
    /// The longest ``reason`` kept.
    public static let maxReasonLength = 120

    public var kind: Kind
    /// The raw code: the renderer's `waitpid` status, or the net error
    /// (negative, `-105`).
    public var code: Int
    /// The code as a name: `SIGTRAP` or `exit 3` for a renderer,
    /// `ERR_NAME_NOT_RESOLVED` for a load; nil when the engine gave none.
    public var codeName: String?
    /// Why the renderer ended (`BrowserProcessExit.Reason`'s raw value:
    /// `crashed`, `killed`, `outOfMemory`, `launchFailed`, `integrityFailure`,
    /// `abnormal`); nil for a load failure.
    public var termination: String?
    /// The page's scheme and host, `https://example.com` (``site(of:)``); nil when unknown.
    public var site: String?
    /// For a load failure: Chromium shows its own interstitial (a certificate warning).
    public var interstitial: Bool
    /// The helper process kind that ended (`renderer`, `extension`,
    /// `gpu-process`, `utility`); nil for a load failure.
    public var processKind: String?
    /// The engine's own short text for a renderer end, at most ``maxReasonLength`` characters.
    public var reason: String?
    /// The engine versions that ran the page.
    public var versions: BrowserEngineVersions

    /// - Parameters:
    ///   - kind: What failed.
    ///   - code: The raw code (``code``).
    ///   - codeName: The code as a name (``codeName``).
    ///   - termination: Why the renderer ended; nil for a load failure.
    ///   - site: The page's scheme and host only.
    ///   - interstitial: Chromium shows its own interstitial.
    ///   - processKind: The helper process kind that ended.
    ///   - reason: The engine's short text; cut to ``maxReasonLength``.
    ///   - versions: The engine versions.
    public init(kind: Kind, code: Int, codeName: String? = nil, termination: String? = nil,
                site: String? = nil, interstitial: Bool = false, processKind: String? = nil, reason: String? = nil,
                versions: BrowserEngineVersions = BrowserEngineVersions()) {
        self.kind = kind
        self.code = code
        self.codeName = codeName
        self.termination = termination
        self.site = site
        self.interstitial = interstitial
        self.processKind = processKind
        self.reason = Self.normalizedReason(reason)
        self.versions = versions
    }

    /// CEF's `OnLoadError` for a page's main frame.
    /// - Parameters:
    ///   - code: The net error (`-105`).
    ///   - name: Chromium's error text, `net::ERR_NAME_NOT_RESOLVED`; the `net::` prefix is dropped.
    ///   - url: The failed address; only its scheme and host are kept.
    ///   - interstitial: Chromium shows its own interstitial for it.
    ///   - versions: The engine versions.
    /// - Returns: The failure.
    public static func loadFailed(code: Int, name: String, url: URL?, interstitial: Bool,
                                  versions: BrowserEngineVersions = BrowserEngineVersions()) -> BrowserEngineFailure {
        let bare = name.hasPrefix("net::") ? String(name.dropFirst("net::".count)) : name
        return BrowserEngineFailure(kind: .loadFailed, code: code, codeName: bare.isEmpty ? nil : bare,
                                    site: site(of: url), interstitial: interstitial, versions: versions)
    }

    /// Whether this is a failure to report: a cancelled load (ERR_ABORTED,
    /// which Stop and every replacing navigation cause) and a load error
    /// with no error code are not.
    public var isReportable: Bool {
        switch kind {
        case .rendererTerminated, .helperEnded: true
        case .loadFailed: code != 0 && code != Self.abortedNetError && codeName != "ERR_ABORTED"
        }
    }

    /// The host part of ``site``, `example.com`; nil when there is none.
    public var host: String? {
        guard let site else { return nil }
        let utf8 = site.utf8
        let end = utf8.endIndex
        var idx = utf8.startIndex
        while idx < end {
            if utf8[idx] == 0x3A {
                let i1 = utf8.index(after: idx)
                if i1 < end && utf8[i1] == 0x2F {
                    let i2 = utf8.index(after: i1)
                    if i2 < end && utf8[i2] == 0x2F {
                        let hostStart = utf8.index(after: i2)
                        return hostStart < end ? String(decoding: utf8[hostStart..<end], as: UTF8.self) : nil
                    }
                }
            }
            idx = utf8.index(after: idx)
        }
        return nil
    }

    /// The same failure on the same site: what a crash loop repeats. Kind,
    /// termination, code and host; for a helper end, the helper kind.
    public var dedupeKey: String {
        let term = termination ?? "-"
        let h = host ?? "-"
        var out = ""
        out.reserveCapacity(kind.rawValue.utf8.count + term.utf8.count + h.utf8.count + 24)
        out.append(kind.rawValue)
        out.append("|")
        out.append(term)
        out.append("|")
        out.append(String(code))
        out.append("|")
        out.append(h)
        if kind == .helperEnded {
            out.append("|")
            out.append(processKind ?? "-")
        }
        return out
    }

    /// `url` as its scheme and host only: `https://example.com` for
    /// `https://user@example.com:8443/a?b#c`, `about:` for `about:blank`,
    /// `file:` for a file. Nil when `url` has no scheme.
    /// - Parameter url: The page's address.
    /// - Returns: The scheme and host, lowercased.
    public static func site(of url: URL?) -> String? {
        guard let url, let rawScheme = url.scheme, !rawScheme.isEmpty else { return nil }
        let scheme = lowercaseFast(rawScheme)
        guard let rawHost = url.host(percentEncoded: false), !rawHost.isEmpty else { return "\(scheme):" }
        let host = lowercaseFast(rawHost)
        var out = ""
        out.reserveCapacity(scheme.utf8.count + 3 + host.utf8.count)
        out.append(scheme)
        out.append("://")
        out.append(host)
        return out
    }

    private static func lowercaseFast(_ text: String) -> String {
        var needsLower = false
        for b in text.utf8 {
            if b >= 0x80 { return text.lowercased() }
            if b >= 0x41 && b <= 0x5A { needsLower = true }
        }
        guard needsLower else { return text }
        var out = [UInt8](repeating: 0, count: text.utf8.count)
        var i = 0
        for b in text.utf8 { out[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b; i += 1 }
        return String(decoding: out, as: UTF8.self)
    }

    private static func normalizedReason(_ reason: String?) -> String? {
        guard let reason, !reason.isEmpty else { return nil }
        let utf8 = reason.utf8
        var isASCII = true
        for b in utf8 where b >= 0x80 { isASCII = false; break }
        if !isASCII {
            let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(trimmed.prefix(Self.maxReasonLength))
        }
        var start = utf8.startIndex, end = utf8.endIndex
        @inline(__always) func isWS(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }
        while start < end, isWS(utf8[start]) { start = utf8.index(after: start) }
        while end > start {
            let p = utf8.index(before: end)
            if isWS(utf8[p]) { end = p } else { break }
        }
        guard start < end else { return nil }
        let len = utf8.distance(from: start, to: end)
        if len <= Self.maxReasonLength {
            if start == utf8.startIndex && end == utf8.endIndex { return reason }
            return String(decoding: utf8[start..<end], as: UTF8.self)
        }
        let cappedEnd = utf8.index(start, offsetBy: Self.maxReasonLength)
        return String(decoding: utf8[start..<cappedEnd], as: UTF8.self)
    }
}
