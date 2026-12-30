import AppKit
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// Pasteboard access shared by clipboard callbacks, paste, and drops.
enum TerminalPasteboard {
    static let selectionName = NSPasteboard.Name("com.cmuxterm.next.selection")

    static func pasteboard(_ location: TerminalPasteboardLocation) -> NSPasteboard {
        switch location {
        case .standard: .general
        case .selection: NSPasteboard(name: selectionName)
        }
    }

    /// Whether a write carries no text at all. An empty OSC 52 write (a remote
    /// shell's, e.g. over SSH during a device-code login) would otherwise
    /// replace the Mac's clipboard with nothing; it is dropped, as in cmux classic.
    static func isBlank(_ items: [TerminalClipboardItem]) -> Bool {
        !items.contains { !$0.text.isEmpty }
    }

    static func write(_ items: [TerminalClipboardItem], to location: TerminalPasteboardLocation) {
        guard !isBlank(items) else { return }
        let pasteboard = pasteboard(location)
        var types: [NSPasteboard.PasteboardType] = []
        for item in items {
            if item.mime.hasPrefix("text/html") {
                types.append(.html)
            } else if item.mime.hasPrefix("text/plain") {
                types.append(.string)
            }
        }
        guard !types.isEmpty else { return }
        pasteboard.declareTypes(types, owner: nil)
        for item in items {
            if item.mime.hasPrefix("text/html") {
                pasteboard.setString(item.text, forType: .html)
            } else if item.mime.hasPrefix("text/plain") {
                pasteboard.setString(item.text, forType: .string)
            }
        }
    }

    /// Text to paste: file URLs become shell-escaped paths, then URLs, then
    /// plain strings. Line endings become LF so Ghostty's unsafe-paste check
    /// sees every line break before an unbracketed paste can submit it.
    static func pasteText(from pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return normalizedLineEndings(urls.map { shellEscaped($0.path) }.joined(separator: " "))
        }
        if let string = pasteboard.string(forType: .string) {
            return normalizedLineEndings(string)
        }
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty {
            return normalizedLineEndings(urls.map(\.absoluteString).joined(separator: " "))
        }
        return nil
    }

    /// ``pasteText(from:)`` on contents already read (same order).
    static func pasteText(from contents: TerminalPasteboardContents) -> String? {
        if !contents.fileURLs.isEmpty {
            return normalizedLineEndings(contents.fileURLs.map { shellEscaped($0.path) }.joined(separator: " "))
        }
        if let string = contents.string { return normalizedLineEndings(string) }
        if !contents.urls.isEmpty {
            return normalizedLineEndings(contents.urls.map(\.absoluteString).joined(separator: " "))
        }
        return nil
    }

    nonisolated static func normalizedLineEndings(_ text: String) -> String {
        var copy = text
        return copy.withUTF8 { buf in
            let count = buf.count
            guard count > 0, let base = buf.baseAddress, memchr(base, 0x0D, count) != nil else { return text }
            var outLen = 0
            var i = 0
            while i < count {
                if buf[i] == 0x0D {
                    outLen += 1
                    i += (i + 1 < count && buf[i + 1] == 0x0A) ? 2 : 1
                } else {
                    outLen += 1
                    i += 1
                }
            }
            return String(unsafeUninitializedCapacity: outLen) { dst in
                var w = 0
                var r = 0
                while r < count {
                    let b = buf[r]
                    if b == 0x0D {
                        dst[w] = 0x0A
                        w += 1
                        r += (r + 1 < count && buf[r + 1] == 0x0A) ? 2 : 1
                    } else {
                        dst[w] = b
                        w += 1
                        r += 1
                    }
                }
                return w
            }
        }
    }

    private nonisolated static let shellSpecialChars: Set<Character> = [
        " ", "\\", "\t", "\n", "\r", "'", "\"", "`", "!", "$", "&", "*",
        "(", ")", "[", "]", "{", "}", "<", ">", "|", ";", "?", "#", "~", "="
    ]
    private nonisolated static let shellSpecialASCII = " \\\t\n\r'\"`!$&*()[]{}<>|;?#~="
    private nonisolated static let shellSpecialMaskLo: UInt64 = {
        var m: UInt64 = 0
        for b in shellSpecialASCII.utf8 where b < 64 { m |= 1 << UInt64(b) }
        return m
    }()
    private nonisolated static let shellSpecialMaskHi: UInt64 = {
        var m: UInt64 = 0
        for b in shellSpecialASCII.utf8 where b >= 64 { m |= 1 << UInt64(b - 64) }
        return m
    }()

    @inline(__always)
    private nonisolated static func isShellSpecialASCII(_ b: UInt8) -> Bool {
        if b < 64 { return (shellSpecialMaskLo & (1 &<< UInt64(b))) != 0 }
        return (shellSpecialMaskHi & (1 &<< UInt64(b - 64))) != 0
    }

    /// Backslash-escapes characters the shell would interpret, matching what
    /// Ghostty inserts for a dropped file.
    nonisolated static func shellEscaped(_ path: String) -> String {
        var copy = path
        let fast: String? = copy.withUTF8 { buf in
            let count = buf.count
            var escapes = 0
            var i = 0
            while i < count {
                let b = buf[i]
                if b >= 0x80 { return nil }
                // Preserve Swift Character("\r\n") grapheme parity (not in shellSpecialChars).
                if b == 0x0D, i + 1 < count, buf[i + 1] == 0x0A {
                    i += 2
                    continue
                }
                if isShellSpecialASCII(b) { escapes += 1 }
                i += 1
            }
            if escapes == 0 { return path }
            return String(unsafeUninitializedCapacity: count + escapes) { dst in
                var w = 0
                var r = 0
                while r < count {
                    let b = buf[r]
                    if b == 0x0D, r + 1 < count, buf[r + 1] == 0x0A {
                        dst[w] = 0x0D
                        dst[w + 1] = 0x0A
                        w += 2
                        r += 2
                        continue
                    }
                    if isShellSpecialASCII(b) {
                        dst[w] = 0x5C
                        w += 1
                    }
                    dst[w] = b
                    w += 1
                    r += 1
                }
                return w
            }
        }
        if let fast { return fast }
        var result = ""
        result.reserveCapacity(path.utf8.count)
        for character in path {
            if shellSpecialChars.contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }
}
