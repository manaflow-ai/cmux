import Foundation
import UniformTypeIdentifiers

/// A Mac file's page on this iPhone: `file:///Users/me/report/index.html` loads in the tab's own web
/// view as `cmux-mac-file://mac/Users/me/report/index.html`, served by `MacFileSchemeHandler` from
/// the Mac's link. Being a real address (not a string with no base), everything beside the file
/// resolves as it does on the Mac: `img.png`, `../shared/a.css`, `sub/clip.mp4`, `/Users/me/x.json`.
/// The bar, the tab's saved address and its Mac keep the `file:` address.
public enum MacFileScheme {
    public static let scheme = "cmux-mac-file"
    /// One origin for every Mac file of a tab (a tab reads one Mac's files).
    public static let host = "mac"
    static let prefix = "\(scheme)://\(host)"

    /// The page address for a Mac `file:` URL (nil: not a Mac file path).
    public static func pageURL(for file: URL) -> URL? {
        guard file.scheme?.lowercased() == "file" else { return nil }
        var components = URLComponents()
        components.scheme = scheme
        components.host = host
        let path = file.path(percentEncoded: true)
        guard path.hasPrefix("/") else { return nil }
        components.percentEncodedPath = path
        components.percentEncodedQuery = file.query(percentEncoded: true)
        components.percentEncodedFragment = file.fragment(percentEncoded: true)
        return components.url
    }

    /// The Mac `file:` URL a page address stands for (nil: not a Mac file page).
    public static func fileURL(for page: URL) -> URL? {
        guard isPage(page) else { return nil }
        var components = URLComponents()
        components.scheme = "file"
        components.host = ""
        let path = page.path(percentEncoded: true)
        components.percentEncodedPath = path.isEmpty ? "/" : path
        components.percentEncodedQuery = page.query(percentEncoded: true)
        components.percentEncodedFragment = page.fragment(percentEncoded: true)
        return components.url
    }

    public static func isPage(_ url: URL?) -> Bool {
        url?.scheme?.lowercased() == scheme
    }

    /// The Mac path a request reads: decoded once (`a%20b.png` is `a b.png`), query and fragment dropped.
    public static func path(of request: URL) -> String? {
        let path = request.path(percentEncoded: false)
        guard path.hasPrefix("/") else { return nil }
        return path
    }

    // MARK: Ranges

    /// A request's `Range: bytes=…` (one range; several are read as the first, as servers may).
    public enum ByteRange: Equatable, Sendable {
        /// `bytes=a-b` or `bytes=a-`.
        case from(Int64, through: Int64?)
        /// `bytes=-n`: the last n bytes.
        case suffix(Int64)

        public init?(header: String?) {
            guard let header = header?.trimmingCharacters(in: .whitespaces), header.lowercased().hasPrefix("bytes=") else { return nil }
            let spec = header.dropFirst(6).split(separator: ",").first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
            let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2 else { return nil }
            if parts[0].isEmpty {
                guard let count = Int64(parts[1]), count > 0 else { return nil }
                self = .suffix(count)
                return
            }
            guard let start = Int64(parts[0]), start >= 0 else { return nil }
            if parts[1].isEmpty {
                self = .from(start, through: nil)
                return
            }
            guard let end = Int64(parts[1]), end >= start else { return nil }
            self = .from(start, through: end)
        }

        /// The bytes `[start, start + count)` of a file of `size` bytes, at most `cap` of them
        /// (a player asks for the rest), or nil when the range starts past the end (416).
        public func resolve(size: Int64, cap: Int64) -> (start: Int64, count: Int64)? {
            switch self {
            case .suffix(let count):
                guard size > 0 else { return nil }
                let start = max(0, size - count)
                return (start, min(size - start, cap))
            case .from(let start, let end):
                guard start < size else { return nil }
                let last = min(end ?? (size - 1), size - 1)
                return (start, min(last - start + 1, cap))
            }
        }
    }

    // MARK: Types

    /// The type a page sees for a Mac file, by its extension; the types WebKit is strict about
    /// (scripts, modules, styles, wasm, fonts, media) are fixed here, the rest come from the system.
    public static func mimeType(forPath path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        if let fixed = fixedTypes[ext] { return fixed }
        if !ext.isEmpty, let type = UTType(filenameExtension: ext)?.preferredMIMEType { return type }
        return "application/octet-stream"
    }

    static let fixedTypes: [String: String] = [
        "html": "text/html", "htm": "text/html", "xhtml": "application/xhtml+xml", "shtml": "text/html",
        "css": "text/css", "js": "text/javascript", "mjs": "text/javascript", "cjs": "text/javascript",
        "jsx": "text/javascript", "map": "application/json", "json": "application/json",
        "jsonl": "application/x-ndjson", "ndjson": "application/x-ndjson", "webmanifest": "application/manifest+json",
        "wasm": "application/wasm", "svg": "image/svg+xml", "svgz": "image/svg+xml",
        "png": "image/png", "apng": "image/apng", "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif",
        "webp": "image/webp", "avif": "image/avif", "heic": "image/heic", "heif": "image/heif", "ico": "image/x-icon",
        "bmp": "image/bmp", "tif": "image/tiff", "tiff": "image/tiff",
        "mp4": "video/mp4", "m4v": "video/mp4", "mov": "video/quicktime", "qt": "video/quicktime",
        "webm": "video/webm", "ogv": "video/ogg", "m3u8": "application/vnd.apple.mpegurl", "ts": "video/mp2t",
        "mp3": "audio/mpeg", "m4a": "audio/mp4", "aac": "audio/aac", "wav": "audio/wav", "ogg": "audio/ogg",
        "oga": "audio/ogg", "opus": "audio/ogg", "flac": "audio/flac", "caf": "audio/x-caf",
        "woff": "font/woff", "woff2": "font/woff2", "ttf": "font/ttf", "otf": "font/otf",
        "pdf": "application/pdf", "txt": "text/plain", "log": "text/plain", "md": "text/plain",
        "markdown": "text/plain", "csv": "text/csv", "tsv": "text/tab-separated-values", "xml": "application/xml",
        "vtt": "text/vtt", "srt": "text/plain", "yaml": "text/plain", "yml": "text/plain", "toml": "text/plain",
        "diff": "text/plain", "patch": "text/plain", "swift": "text/plain", "rs": "text/plain", "py": "text/plain",
        "sh": "text/plain",
    ]

    /// Text a page reads as text (a charset applies; `file:` addresses in it are rewritten when markup,
    /// styles or scripts).
    public static func isText(_ mime: String) -> Bool {
        mime.hasPrefix("text/") || ["application/json", "application/xml", "application/xhtml+xml", "image/svg+xml",
                                     "application/manifest+json", "application/x-ndjson"].contains(mime)
    }

    /// Markup, styles and scripts: their `file:` addresses are made page addresses.
    public static func rewritesAddresses(_ mime: String) -> Bool {
        ["text/html", "application/xhtml+xml", "text/css", "text/javascript", "image/svg+xml"].contains(mime)
    }

    /// Media and anything large a player or viewer reads in parts.
    public static func isMedia(_ mime: String) -> Bool {
        mime.hasPrefix("video/") || mime.hasPrefix("audio/") || mime == "application/vnd.apple.mpegurl"
    }

    /// The `Content-Type` for text whose first bytes are `head`: the file's own declaration wins
    /// (a BOM, `<meta charset>`, `@charset`; no charset given, so the page's applies), else UTF-8
    /// when the bytes are UTF-8 (as nearly every agent's report is, many without a meta tag), else
    /// none (WebKit guesses, as it does for a `file:` page on the Mac).
    public static func contentType(_ mime: String, head: Data) -> String {
        guard isText(mime) else { return mime }
        if head.starts(with: [0xEF, 0xBB, 0xBF]) || head.starts(with: [0xFE, 0xFF]) || head.starts(with: [0xFF, 0xFE]) {
            return mime
        }
        let sample = String(decoding: head.prefix(4096), as: UTF8.self).lowercased()
        if sample.contains("charset") || sample.contains("encoding=") { return mime }
        return isUTF8Prefix(head) ? "\(mime); charset=utf-8" : mime
    }

    /// Whether `data` is UTF-8, allowing a character cut at its end (a first chunk).
    static func isUTF8Prefix(_ data: Data) -> Bool {
        if String(data: data, encoding: .utf8) != nil { return true }
        // Only a real cut: a lead byte near the end followed by fewer continuation bytes than it
        // needs. Dropping any 1-3 bytes would call `<p>\u{E9}\u{E8} ` (Latin-1) UTF-8.
        let bytes = [UInt8](data.suffix(4))
        guard let lead = bytes.lastIndex(where: { $0 & 0xC0 != 0x80 }) else { return false }
        let needs: Int
        switch bytes[lead] {
        case 0xC2...0xDF: needs = 2
        case 0xE0...0xEF: needs = 3
        case 0xF0...0xF4: needs = 4
        default: return false
        }
        let tail = bytes.count - lead
        guard tail < needs else { return false }
        return String(data: data.dropLast(tail), encoding: .utf8) != nil
    }

    // MARK: localhost

    /// The longest address ``loopbackPorts(in:)`` reads (`https://127.0.0.1:65535`, `[::1]` is shorter).
    static let longestLoopbackAddress = "https://127.0.0.1:65535".utf8.count

    /// The Mac `localhost` ports a page names (`http://localhost:8000/x.png`, `127.0.0.1:5173`): the
    /// phone forwards them before the page asks, so its pictures and calls to a dev server load.
    public static func loopbackPorts(in data: Data) -> Set<UInt16> {
        let text = String(decoding: data, as: UTF8.self)
        var ports: Set<UInt16> = []
        for match in text.matches(of: /(?i)https?:\/\/(?:localhost|127\.0\.0\.1|\[::1\]):([0-9]{2,5})/) {
            if let port = UInt16(match.1), port > 0 { ports.insert(port) }
        }
        return ports
    }
}

/// Rewrites the `file:` addresses in a stream of markup, styles or scripts to page addresses
/// (`file:///Users/me/a.png` → `cmux-mac-file://mac/Users/me/a.png`), across chunk boundaries.
/// Only addresses a page would load: after a quote, `=`, `(` (CSS `url(`), `,` (a `srcset`'s next
/// candidate) or a backtick, with spaces between; an address written as prose (`<code>file:///x</code>`)
/// stays as the person sees it on the Mac.
public struct MacFileAddressRewriter {
    static let needles: [(from: [UInt8], to: [UInt8])] = [
        (Array("file://localhost/".utf8), Array("\(MacFileScheme.prefix)/".utf8)),
        (Array("file:///".utf8), Array("\(MacFileScheme.prefix)/".utf8)),
        // `'file://' + path`: the path brings its own `/`.
        (Array("file://".utf8), Array(MacFileScheme.prefix.utf8)),
    ]
    static let longest = needles.map(\.from.count).max() ?? 0
    static let openers: Set<UInt8> = Set("\"'=(,`".utf8)
    static let spaces: Set<UInt8> = Set(" \t\r\n".utf8)

    /// Bytes held back: the end of a chunk that may be the start of a needle, and the last
    /// non-space byte before it.
    private var carry: [UInt8] = []
    private var before: UInt8?
    public private(set) var rewrites = 0

    public init() {}

    /// The rewritten bytes of `chunk` that are final (some may be held for the next chunk).
    public mutating func feed(_ chunk: Data) -> Data {
        let bytes = carry + Array(chunk)
        carry = []
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count + 32)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "f") || byte == UInt8(ascii: "F") {
                let rest = bytes.count - index
                if rest < Self.longest, Self.couldStartNeedle(bytes[index...]) {
                    carry = Array(bytes[index...])
                    return Data(out)
                }
                if let before, Self.openers.contains(before), let needle = Self.match(bytes, at: index) {
                    out += needle.to
                    index += needle.from.count
                    rewrites += 1
                    self.before = UInt8(ascii: "/")
                    continue
                }
            }
            out.append(byte)
            if !Self.spaces.contains(byte) { before = byte }
            index += 1
        }
        return Data(out)
    }

    /// The bytes still held at the end of the stream.
    public mutating func finish() -> Data {
        defer { carry = [] }
        return Data(carry)
    }

    static func match(_ bytes: [UInt8], at index: Int) -> (from: [UInt8], to: [UInt8])? {
        for needle in needles where index + needle.from.count <= bytes.count {
            var same = true
            for (offset, expected) in needle.from.enumerated() where lower(bytes[index + offset]) != expected {
                same = false
                break
            }
            if same { return needle }
        }
        return nil
    }

    static func couldStartNeedle(_ tail: ArraySlice<UInt8>) -> Bool {
        needles.contains { needle in
            tail.count < needle.from.count && zip(tail, needle.from).allSatisfy { lower($0) == $1 }
        }
    }

    static func lower(_ byte: UInt8) -> UInt8 {
        (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte) ? byte + 32 : byte
    }
}
