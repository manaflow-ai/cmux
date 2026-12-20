import AppKit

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
        let plainTextItems = plainTextItems(from: items)
        guard !plainTextItems.isEmpty else { return }
        pasteboard.declareTypes([.string], owner: nil)
        for item in plainTextItems {
            pasteboard.setString(item.text, forType: .string)
        }
    }

    /// Terminal selection copies can include a Ghostty-generated HTML representation with the
    /// terminal's cell colors. Keep the system clipboard plain so rich-text destinations do not
    /// adopt the terminal theme.
    static func plainTextItems(from items: [TerminalClipboardItem]) -> [TerminalClipboardItem] {
        items.filter { $0.mime.hasPrefix("text/plain") }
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

    private static func normalizedLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Backslash-escapes characters the shell would interpret, matching what
    /// Ghostty inserts for a dropped file.
    static func shellEscaped(_ path: String) -> String {
        let special: Set<Character> = [" ", "\\", "\t", "\n", "\r", "'", "\"", "`", "!", "$", "&", "*", "(", ")", "[", "]", "{", "}", "<", ">", "|", ";", "?", "#", "~", "="]
        var result = ""
        result.reserveCapacity(path.count)
        for character in path {
            if special.contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }
}
