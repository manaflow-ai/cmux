import Foundation

/// The one per-page Content Security Policy mechanism (decided 2026-10-04 for the agent page's
/// loopback connections and frames and the diff page's WebAssembly and provider connection). The
/// scheme handler sends it as the response header, the only CSP a page gets. Every page starts
/// strict: no network, no frames, inline script and style only; a first-party page may add
/// `connect-src`, `frame-src`, `media-src` and extra `img-src` sources and the one script keyword
/// `'wasm-unsafe-eval'`. A page that
/// ships its script as files may also turn inline script off (``inlineScript``), which only narrows
/// the policy. App pages (``PageDescriptor/appPage(id:resource:namespaces:)``) always get the strict
/// policy.
public nonisolated struct PageCSP: Sendable, Hashable {
    /// `connect-src` sources (`ws://127.0.0.1:*`, the page's own provider endpoint).
    public var connect: [String]
    /// `frame-src` sources (loopback previews).
    public var frame: [String]
    /// `media-src` sources (video and audio a page plays from a loopback server, such as the daemon's
    /// attachment links). None: no media.
    public var media: [String]
    /// Extra `img-src` sources beside `'self'` and `data:` (the GitHub page's image proxy hosts). None:
    /// no remote image.
    public var image: [String]
    /// Extra `script-src` keywords; only ``allowedScriptKeywords`` are kept.
    public var script: [String]
    /// False drops `'unsafe-inline'` from `script-src`: the page runs only same-origin script files,
    /// so markup injected into it (an agent's output) cannot run script.
    public var inlineScript: Bool

    public static let allowedScriptKeywords: Set<String> = ["'wasm-unsafe-eval'"]
    public static let strict = PageCSP()

    private static let strictInlineHeader =
        "default-src 'none'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self' data:; worker-src 'self'"
    private static let strictNoInlineHeader =
        "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self' data:; worker-src 'self'"

    public init(
        connect: [String] = [], frame: [String] = [], media: [String] = [], image: [String] = [], script: [String] = [],
        inlineScript: Bool = true
    ) {
        self.connect = connect
        self.frame = frame
        self.media = media
        self.image = image
        self.script = script
        self.inlineScript = inlineScript
    }

    package static let base: [(String, [String])] = [
        ("default-src", ["'none'"]), ("script-src", ["'self'", "'unsafe-inline'"]),
        ("style-src", ["'self'", "'unsafe-inline'"]), ("img-src", ["'self'", "data:"]), ("font-src", ["'self'", "data:"]),
        // Inline attachment thumbnails decode in this page's bundled same-origin worker.
        ("worker-src", ["'self'"]),
    ]

    /// The header value. A source with a character that could end or split a directive is dropped.
    public var header: String {
        if connect.isEmpty && frame.isEmpty && media.isEmpty && image.isEmpty && script.isEmpty {
            return inlineScript ? Self.strictInlineHeader : Self.strictNoInlineHeader
        }
        var out = String()
        out.reserveCapacity(192 + (connect.count + frame.count + media.count + image.count + script.count) * 32)
        out.append(inlineScript ? "default-src 'none'; script-src 'self' 'unsafe-inline'" : "default-src 'none'; script-src 'self'")
        for keyword in script where Self.allowedScriptKeywords.contains(keyword) {
            out.append(" ")
            out.append(keyword)
        }
        out.append("; style-src 'self' 'unsafe-inline'; img-src 'self' data:")
        for src in image where Self.isCleanSource(src) {
            out.append(" ")
            out.append(src)
        }
        out.append("; font-src 'self' data:; worker-src 'self'")
        Self.appendDirective("connect-src", sources: connect, to: &out)
        Self.appendDirective("frame-src", sources: frame, to: &out)
        Self.appendDirective("media-src", sources: media, to: &out)
        return out
    }

    private static func appendDirective(_ name: String, sources: [String], to out: inout String) {
        var wroteHeader = false
        for src in sources where isCleanSource(src) {
            if !wroteHeader {
                out.append("; ")
                out.append(name)
                wroteHeader = true
            }
            out.append(" ")
            out.append(src)
        }
    }

    private static func isCleanSource(_ source: String) -> Bool {
        guard !source.isEmpty else { return false }
        var copy = source
        let fast: Bool? = copy.withUTF8 { bytes in
            for b in bytes {
                if b == 0x3B || b == 0x2C || b == 0x20 || (b >= 0x09 && b <= 0x0D) { return false }
                if b >= 0x80 { return nil }
            }
            return true
        }
        if let fast { return fast }
        return !source.contains(where: { $0 == ";" || $0 == "," || $0.isWhitespace })
    }
}
