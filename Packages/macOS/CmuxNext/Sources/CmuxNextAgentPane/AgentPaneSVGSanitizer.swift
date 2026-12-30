import Foundation

/// Rebuilds an SVG file without what could run, load or link anything: `script`, `foreignObject`
/// and embedded documents, every `on*` attribute, any attribute or `<style>` whose CSS could
/// reach outside (``reachesOut(_:)``), and any `href` that is not a fragment (`#id`). An `<a>` becomes a plain
/// `<g>`: its content still draws, but nothing in the image is a link (media-safety R7). Only SVG
/// elements are kept (an XHTML `<img>` loads its `src` even inside an SVG), written without a prefix
/// under the root's own `xmlns`; an attribute keeps only the `xlink:` namespace or `xml:space` and
/// `xml:lang` (never `xml:base`, which would point a fragment reference outside). No DTD,
/// entity or processing instruction is read. The page draws the result only as an `<img>`, where
/// WebKit runs no script and loads nothing either; this is the second wall.
nonisolated final class AgentPaneSVGSanitizer: NSObject, XMLParserDelegate {
    private static let droppedElements: Set<String> = [
        "script", "foreignobject", "iframe", "object", "embed", "audio", "video", "handler", "listener", "set", "animate",
    ]

    private var output: [UInt8] = []
    private var skipping = 0
    /// The text of the `<style>` being read, kept or dropped whole at its end: a reference the
    /// parser splits (around an entity) is judged as one. An element inside a style is dropped.
    private var style: String?
    private var sawRoot = false
    private var failed = false
    /// The namespace each prefix names (`""` for the default), one scope per open element.
    private var scopes: [[String: String]?] = []

    private static let svgNamespace = "http://www.w3.org/2000/svg"
    private static let xlinkNamespace = "http://www.w3.org/1999/xlink"
    private static let rootNamespacesUTF8 = Array(" xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\"".utf8)
    private static let ampUTF8: [UInt8] = [0x26, 0x61, 0x6D, 0x70, 0x3B]   // &amp;
    private static let ltUTF8: [UInt8] = [0x26, 0x6C, 0x74, 0x3B]          // &lt;
    private static let gtUTF8: [UInt8] = [0x26, 0x67, 0x74, 0x3B]          // &gt;
    private static let quotUTF8: [UInt8] = [0x26, 0x71, 0x75, 0x6F, 0x74, 0x3B] // &quot;

    static func sanitize(_ data: Data) -> Data? {
        let delegate = AgentPaneSVGSanitizer()
        delegate.output.reserveCapacity(min(data.count, 64 * 1024))
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), delegate.sawRoot, !delegate.failed else { return nil }
        return Data(delegate.output)
    }

    static func escape(_ text: String) -> String {
        var copy = text
        return copy.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return "" }
            let n = bytes.count
            var first = -1
            for i in 0..<n {
                let b = base[i]
                if b == 0x26 || b == 0x3C || b == 0x3E || b == 0x22 { first = i; break }
            }
            if first < 0 { return text }
            var out: [UInt8] = []
            out.reserveCapacity(n + 16)
            appendEscapedBytes(base: base, count: n, firstEscape: first, to: &out)
            return String(decoding: out, as: UTF8.self)
        }
    }

    private static func appendEscaped(_ text: String, to out: inout [UInt8]) {
        var text = text
        text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return }
            let n = bytes.count
            var first = -1
            for i in 0..<n {
                let b = base[i]
                if b == 0x26 || b == 0x3C || b == 0x3E || b == 0x22 { first = i; break }
            }
            if first < 0 {
                out.append(contentsOf: bytes)
                return
            }
            appendEscapedBytes(base: base, count: n, firstEscape: first, to: &out)
        }
    }

    private static func appendEscapedBytes(base: UnsafePointer<UInt8>, count n: Int, firstEscape: Int, to out: inout [UInt8]) {
        var chunkStart = 0
        for i in firstEscape..<n {
            let b = base[i]
            if b != 0x26 && b != 0x3C && b != 0x3E && b != 0x22 { continue }
            if i > chunkStart { out.append(contentsOf: UnsafeBufferPointer(start: base + chunkStart, count: i - chunkStart)) }
            switch b {
            case 0x26: out.append(contentsOf: ampUTF8)
            case 0x3C: out.append(contentsOf: ltUTF8)
            case 0x3E: out.append(contentsOf: gtUTF8)
            default: out.append(contentsOf: quotUTF8)
            }
            chunkStart = i + 1
        }
        if chunkStart < n { out.append(contentsOf: UnsafeBufferPointer(start: base + chunkStart, count: n - chunkStart)) }
    }

    /// The attributes only a link has; an `<a>` rebuilt as a `<g>` drops them.
    private static let linkAttributes: Set<String> = ["target", "download", "ping", "rel", "hreflang", "referrerpolicy", "type"]

    private static func keeps(_ name: String, _ value: String, link: Bool = false) -> Bool {
        var nameCopy = name
        let asciiCheck: Bool? = nameCopy.withUTF8 { bytes -> Bool? in
            guard let base = bytes.baseAddress else { return true }
            let n = bytes.count
            for i in 0..<n where base[i] >= 0x80 { return nil }
            if n >= 2 && (base[0] | 0x20) == 0x6F && (base[1] | 0x20) == 0x6E { return false } // "on..."
            let isHref = (n == 4 && (base[0] | 0x20) == 0x68 && (base[1] | 0x20) == 0x72 && (base[2] | 0x20) == 0x65 && (base[3] | 0x20) == 0x66)
                || (n >= 5 && base[n - 5] == 0x3A && (base[n - 4] | 0x20) == 0x68 && (base[n - 3] | 0x20) == 0x72 && (base[n - 2] | 0x20) == 0x65 && (base[n - 1] | 0x20) == 0x66)
            if isHref { return !link && value.utf8.first == 0x23 }
            if link { return nil }
            return true
        }
        if let keep = asciiCheck {
            guard keep else { return false }
            return !reachesOut(value)
        }
        let lower = name.lowercased()
        if lower.hasPrefix("on") { return false }
        if lower == "href" || lower.hasSuffix(":href") { return !link && value.hasPrefix("#") }
        if link, linkAttributes.contains(lower) { return false }
        return !reachesOut(value)
    }

    /// A qualified name's prefix (`""` for none) and local name.
    private static func split(_ name: String) -> (prefix: Substring, local: Substring) {
        guard let colon = name.firstIndex(of: ":") else { return ("", name[...]) }
        return (name[..<colon], name[name.index(after: colon)...])
    }

    /// The namespace `prefix` names in the open elements. An SVG with no default `xmlns` still reads
    /// as SVG; an undeclared prefix names none.
    private func namespace(of prefix: String) -> String? {
        for scope in scopes.reversed() {
            if let uri = scope?[prefix] { return uri }
        }
        return prefix.isEmpty ? Self.svgNamespace : nil
    }

    /// The name an attribute is written under, nil when it is dropped: no namespace declaration (the
    /// root declares SVG and XLink itself), and of the prefixed ones only XLink, `xml:space` and `xml:lang`.
    private func attributeName(_ name: String) -> String? {
        let (prefix, local) = Self.split(name)
        if prefix.isEmpty { return name == "xmlns" ? nil : name }
        if prefix == "xml" { return (local == "space" || local == "lang") ? name : nil }
        if prefix == "xmlns" { return nil }
        return namespace(of: String(prefix)) == Self.xlinkNamespace ? "xlink:" + local : nil
    }

    /// Whether CSS `text` could reach outside the image. Any backslash is refused, not decoded (a
    /// CSS escape spells `url(` or `@import` as it likes: `u\72l(`); comments are dropped before
    /// the check, so none splits a word. Then an `@import`, an `image-set(` or `src(` (each takes
    /// a bare string), or a `url(` that is not a fragment (`url(#id)`), quoted or not.
    private static let cssCommentRegex = try? NSRegularExpression(pattern: #"/\*[\s\S]*?(\*/|$)"#)

    static func reachesOut(_ text: String) -> Bool {
        var text = text
        let fast: Bool? = text.withUTF8 { bytes -> Bool? in
            guard let base = bytes.baseAddress else { return false }
            let n = bytes.count
            var winHi: UInt16 = 0
            var win8: UInt64 = 0
            var emitted = 0
            var expectHashAfterURL = false
            var i = 0
            while i < n {
                let b = base[i]
                if b == 0x5C { return true }
                if b >= 0x80 { return nil }
                if b == 0x2F && i + 1 < n && base[i + 1] == 0x2A {
                    i += 2
                    while i < n {
                        let cb = base[i]
                        if cb == 0x5C { return true }
                        if cb >= 0x80 { return nil }
                        if cb == 0x2A && i + 1 < n && base[i + 1] == 0x2F { i += 2; break }
                        i += 1
                    }
                    continue
                }
                i += 1
                if b == 0x20 || b == 0x22 || b == 0x27 || (b >= 0x09 && b <= 0x0D) { continue }
                let c = (b >= 0x41 && b <= 0x5A) ? (b &+ 32) : b
                if expectHashAfterURL {
                    if c != 0x23 { return true }
                    expectHashAfterURL = false
                }
                winHi = (winHi << 8) | UInt16(win8 >> 56)
                win8 = (win8 << 8) | UInt64(c)
                emitted += 1
                if c == 0x28 {
                    if emitted >= 4 {
                        let tail4 = UInt32(truncatingIfNeeded: win8)
                        if tail4 == 0x7372_6328 { return true } // "src("
                        if tail4 == 0x7572_6C28 { expectHashAfterURL = true } // "url("
                    }
                    if emitted >= 10 && winHi == 0x696D && win8 == 0x6167_652D_7365_7428 { return true } // "image-set("
                } else if c == 0x74 {
                    if emitted >= 7 && (win8 & 0x00FF_FFFF_FFFF_FFFF) == 0x4069_6D70_6F72_74 { return true } // "@import"
                }
            }
            return expectHashAfterURL
        }
        if let fast { return fast }
        if text.contains("\\") { return true }
        let bare = cssCommentRegex?.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "") ?? text
        let compact = bare.lowercased().filter { !$0.isWhitespace && $0 != "\"" && $0 != "'" }
        if ["@import", "image-set(", "src("].contains(where: { compact.contains($0) }) { return true }
        return compact.components(separatedBy: "url(").dropFirst().contains { !$0.hasPrefix("#") }
    }

    /// Ends the `<style>` being read: its text, unless its CSS could reach outside.
    private func endStyle() {
        guard let text = style else { return }
        style = nil
        if !Self.reachesOut(text) { Self.appendEscaped(text, to: &output) }
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
                attributes: [String: String] = [:]) {
        var scope: [String: String]?
        for (name, value) in attributes {
            if name == "xmlns" {
                if scope == nil { scope = [:] }
                scope?[""] = value
            } else if name.hasPrefix("xmlns:") {
                if scope == nil { scope = [:] }
                scope?[String(name.dropFirst(6))] = value
            }
        }
        scopes.append(scope)
        let (prefix, local) = Self.split(elementName)
        let svg = namespace(of: prefix.isEmpty ? "" : String(prefix)) == Self.svgNamespace, root = !sawRoot
        let localLower = local.lowercased()
        if root {
            guard localLower == "svg", svg else {
                failed = true
                parser.abortParsing()
                return
            }
            sawRoot = true
        }
        if skipping > 0 || style != nil || !svg || Self.droppedElements.contains(localLower) {
            skipping += 1
            return
        }
        let link = localLower == "a"
        output.append(0x3C) // '<'
        if link { output.append(0x67) } else { output.append(contentsOf: local.utf8) }
        if root { output.append(contentsOf: Self.rootNamespacesUTF8) }
        if !attributes.isEmpty {
            var written: Set<String> = []
            for (name, value) in attributes.sorted(by: { $0.key < $1.key }) {
                guard let kept = attributeName(name), Self.keeps(kept, value, link: link), written.insert(kept).inserted else { continue }
                output.append(0x20)
                output.append(contentsOf: kept.utf8)
                output.append(0x3D); output.append(0x22) // ="
                Self.appendEscaped(value, to: &output)
                output.append(0x22)
            }
        }
        output.append(0x3E) // '>'
        if local == "style" { style = "" }
        if output.count > AgentPaneReplyImages.maximumBytes { failed = true; parser.abortParsing() }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        if !scopes.isEmpty { scopes.removeLast() }
        if skipping > 0 {
            skipping -= 1
            return
        }
        endStyle()
        let local = Self.split(elementName).local
        output.append(0x3C); output.append(0x2F) // </
        if local == "a" || local == "A" { output.append(0x67) } else { output.append(contentsOf: local.utf8) }
        output.append(0x3E)
    }

    private func text(_ text: String) {
        guard skipping == 0 else { return }
        if style != nil { style? += text } else { Self.appendEscaped(text, to: &output) }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text(string)
    }

    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        text(String(decoding: CDATABlock, as: UTF8.self))
    }
}
