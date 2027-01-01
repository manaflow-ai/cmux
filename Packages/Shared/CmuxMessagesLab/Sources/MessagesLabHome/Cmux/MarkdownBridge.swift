import CCmuxChatMarkdown
import Foundation

/// The chat markdown parser is Rust (cmux-tui/crates/cmux-chat-markdown, the Home transcript's
/// parser moved from MarkdownParser.swift): this asks it and decodes its bytes (the format is
/// `src/encode.rs`) into the engine's `MDDocument`. The link policy answers through
/// `MarkdownLinkPolicy.sanitize` during the call; the image placeholders are the localized forms.
enum MarkdownBridge {
    private static let wholeText = UInt32.max

    static func mightContain(_ text: String) -> Bool {
        var t = text
        return t.withUTF8 { cmux_chat_markdown_might_contain($0.baseAddress, $0.count) }
    }

    /// A whole text.
    static func document(_ text: String) -> MDDocument {
        run(text, from: wholeText) { r in
            let rich = r.u8() != 0
            return MDDocument(blocks: r.blocks(), isRich: rich)
        } ?? MDDocument(blocks: [], isRich: false)
    }

    /// The top-level blocks from source line `from` on, line ranges counted from the text's start
    /// (a stream's re-parse of its last block).
    static func tail(_ text: String, from: Int) -> [MDBlock] {
        run(text, from: UInt32(clamping: max(0, from))) { r in r.blocks() } ?? []
    }

    private static let allows: CmuxChatMarkdownAllowsFn = { _, url, len in
        guard let url else { return false }
        let s = String(decoding: UnsafeBufferPointer(start: url, count: len), as: UTF8.self)
        return MarkdownLinkPolicy.sanitize(s) != nil
    }

    private static func run<R>(_ text: String, from: UInt32, _ decode: (inout Reader) -> R) -> R? {
        let empty = Array(MarkdownLinkPolicy.imagePlaceholder("").utf8)
        let template = Array(MessagesLabLocalization.string("markdown.image.placeholder", "[Image: %@]").utf8)
        var t = text
        return t.withUTF8 { tb in
            empty.withUnsafeBufferPointer { eb in
                template.withUnsafeBufferPointer { pb -> R? in
                    var policy = CmuxChatMarkdownPolicy(
                        allows: allows, ctx: nil,
                        image_empty: eb.baseAddress, image_empty_len: eb.count,
                        image_template: pb.baseAddress, image_template_len: pb.count)
                    var n = 0
                    guard let p = cmux_chat_markdown_parse(tb.baseAddress, tb.count, from, &policy, &n) else { return nil }
                    defer { cmux_chat_markdown_free(p, n) }
                    var reader = Reader(bytes: UnsafeBufferPointer(start: p, count: n))
                    let out = decode(&reader)
                    return reader.bad ? nil : out
                }
            }
        }
    }

    /// Little-endian reads with bounds checks: a short or malformed buffer sets `bad` and the
    /// parse reads as failed (an empty document), never traps.
    struct Reader {
        let bytes: UnsafeBufferPointer<UInt8>
        var at = 0
        var bad = false

        init(bytes: UnsafeBufferPointer<UInt8>) { self.bytes = bytes }

        mutating func u8() -> UInt8 {
            guard let b = bytes.dropFirst(at).first else { bad = true; return 0 }
            at += 1
            return b
        }

        private mutating func uint(_ width: Int) -> UInt64 {
            guard bytes.count - at >= width else { bad = true; at = bytes.count; return 0 }
            var v: UInt64 = 0
            for (k, b) in bytes.dropFirst(at).prefix(width).enumerated() {
                v |= UInt64(truncatingIfNeeded: b) << UInt64(truncatingIfNeeded: 8 * k)
            }
            at += width
            return v
        }

        mutating func u16() -> UInt16 { UInt16(truncatingIfNeeded: uint(2)) }
        mutating func u32() -> Int { Int(truncatingIfNeeded: uint(4)) }
        mutating func i64() -> Int { Int(truncatingIfNeeded: Int64(bitPattern: uint(8))) }

        /// A count, refused when it claims more items than bytes remain.
        mutating func count() -> Int {
            let n = u32()
            if n > bytes.count - at { bad = true; return 0 }
            return n
        }

        mutating func string() -> String {
            let n = u32()
            guard n <= bytes.count - at else { bad = true; at = bytes.count; return "" }
            defer { at += n }
            return String(decoding: bytes.dropFirst(at).prefix(n), as: UTF8.self)
        }

        mutating func text() -> MDText {
            let body = string()
            var spans: [MDSpan] = []
            for _ in 0..<count() where !bad {
                let location = u32(), length = u32()
                let style = MDStyle(rawValue: u16())
                let flags = u8()
                let link = flags & 1 != 0 ? self.string() : nil
                let image = flags & 2 != 0 ? self.string() : nil
                spans.append(MDSpan(location: location, length: length, style: style, link: link, image: image))
            }
            return MDText(string: body, spans: spans)
        }

        mutating func texts() -> [MDText] {
            var out: [MDText] = []
            for _ in 0..<count() where !bad { out.append(text()) }
            return out
        }

        mutating func blocks() -> [MDBlock] {
            var out: [MDBlock] = []
            for _ in 0..<count() where !bad { out.append(block()) }
            return out
        }

        mutating func block() -> MDBlock {
            let kind = u8(), flags = u8()
            let first = u32(), after = u32()
            let k: MDBlock.Kind
            switch kind {
            case 0: k = .paragraph(text())
            case 1:
                let level = Int(truncatingIfNeeded: u8())
                k = .heading(level: level, text())
            case 2:
                let lang = string(), body = string(), f = u8()
                k = .code(lang: lang, text: body, fenced: f & 1 != 0, closed: f & 2 != 0)
            case 3: k = .quote(blocks())
            case 4:
                let f = u8(), start = i64()
                var items: [MDItem] = []
                for _ in 0..<count() where !bad {
                    let marker = string(), task = u8()
                    items.append(MDItem(marker: marker, task: task == 0 ? nil : task == 2, blocks: blocks()))
                }
                k = .list(MDList(ordered: f & 1 != 0, start: start, loose: f & 2 != 0, items: items))
            case 5:
                var aligns: [MDAlign] = []
                for _ in 0..<count() where !bad {
                    switch u8() {
                    case 1: aligns.append(.left)
                    case 2: aligns.append(.center)
                    case 3: aligns.append(.right)
                    default: aligns.append(.none)
                    }
                }
                let header = texts()
                var rows: [[MDText]] = []
                for _ in 0..<count() where !bad { rows.append(texts()) }
                k = .table(MDTable(aligns: aligns, header: header, rows: rows))
            case 6: k = .rule
            default: bad = true; k = .rule
            }
            return MDBlock(kind: k, rich: flags & 1 != 0, blankBefore: flags & 2 != 0,
                           lines: first <= after ? first..<after : 0..<0)
        }
    }
}
