import Foundation

/// What a system banner says, built from what the app knows for sure (where) and what the poster
/// said (state and message): title = `workspace › tab [· machine]`, subtitle = the state headline
/// (`Claude finished`, `Needs input`) and the poster's subtitle, body = the message as plain text.
/// The app writes the title, so a terminal program cannot pose as another terminal.
/// (~/fun/cmux-prompts/logs/notifications-DESIGN.md)
package nonisolated struct NotificationBannerFormatter {
    /// The body's length limit: about four banner lines.
    package var maxBodyCharacters = 240
    /// A workspace or tab name's length limit in the title.
    package var maxNameCharacters = 40

    /// The banner for a notification whose headline is `headline` (the daemon's title, an OSC
    /// 7501 alert's localized title, a burst digest's count). `workspace` nil (no tab in the
    /// store) keeps the headline as the title. `plain` false keeps the body's lines as given
    /// (an approval's command).
    package func content(headline: String, posterSubtitle: String?, body: String, workspace: String?, tab: String?,
                 host: String?, plain: Bool = true) -> NotificationBannerContent {
        let headline = NotificationBannerFastPath.trimWhitespacesAndNewlines(headline)
        let poster = posterSubtitle.flatMap(nonEmpty)
        let text = plain ? plainText(body) : body
        guard let workspace = workspace.flatMap(nonEmpty) else {
            return NotificationBannerContent(title: nonEmpty(headline) ?? tab.flatMap(nonEmpty) ?? "cmux", subtitle: poster, body: text)
        }
        let tabName = tab.flatMap(nonEmpty).flatMap { $0 == workspace ? nil : $0 }
        var title = clip(workspace, to: maxNameCharacters)
        if let tabName { title += " › " + clip(tabName, to: maxNameCharacters) }
        if let host = host.flatMap(nonEmpty) { title += " · " + host }
        var state = headline
        // "Fix login needs input" in tab "Fix login": the title already names the chat.
        if let tabName, state.utf8.count > tabName.utf8.count + 1, state.hasPrefix(tabName) {
            let afterTab = state.utf8.index(state.startIndex, offsetBy: tabName.utf8.count)
            if afterTab < state.endIndex && state.utf8[afterTab] == 0x20 {
                let restStart = state.utf8.index(after: afterTab)
                if restStart < state.endIndex {
                    let firstByte = state.utf8[restStart]
                    if firstByte >= 0x61 && firstByte <= 0x7A {
                        var bytes = Array(state.utf8[restStart...])
                        bytes[0] = firstByte &- 32
                        state = String(decoding: bytes, as: UTF8.self)
                    } else if firstByte < 0x80 {
                        state = String(state[restStart...])
                    } else {
                        let rest = state[restStart...]
                        state = rest.prefix(1).uppercased() + rest.dropFirst()
                    }
                }
            }
        }
        let cleanState = nonEmpty(state)
        let subtitle: String?
        switch (cleanState, poster) {
        case let (s?, p?): subtitle = s + " · " + p
        case let (s?, nil): subtitle = s
        case let (nil, p?): subtitle = p
        case (nil, nil): subtitle = nil
        }
        return NotificationBannerContent(title: title, subtitle: subtitle, body: text)
    }

    /// `markdown` as banner text: no heading, quote or emphasis marks, links and images as their
    /// text, code fences dropped (their code kept), list items as bullets, blank lines removed,
    /// cut on a word to ``maxBodyCharacters`` with an ellipsis.
    private nonisolated static let boldRegex = try? NSRegularExpression(pattern: #"(\*\*|__)(\S(?:.*?\S)?)\1"#)
    // Single-star emphasis, not `2*3*4`: the opening star follows no word character.
    private nonisolated static let italicRegex = try? NSRegularExpression(pattern: #"(^|[^\w*])\*(\S(?:[^*]*?\S)?)\*(?![\w*])"#)
    private nonisolated static let strikeRegex = try? NSRegularExpression(pattern: #"~~(.+?)~~"#)

    private nonisolated static func replace(_ line: inout String, with regex: NSRegularExpression?, template: String) {
        guard let regex else { return }
        line = regex.stringByReplacingMatches(in: line, range: NSRange(line.startIndex..., in: line), withTemplate: template)
    }

    package func plainText(_ markdown: String) -> String {
        let utf8 = markdown.utf8
        var lines: [String] = []
        var totalChars = 0
        var cursor = utf8.startIndex
        while cursor < utf8.endIndex {
            var nl = cursor
            while nl < utf8.endIndex && utf8[nl] != 0x0A { utf8.formIndex(after: &nl) }
            let raw = markdown[cursor..<nl]
            cursor = nl < utf8.endIndex ? utf8.index(after: nl) : utf8.endIndex
            var slice = NotificationBannerFastPath.trimWhitespaces(raw)
            if slice.isEmpty { continue }
            let firstByte = slice.utf8[slice.startIndex]
            if (firstByte == 0x60 && slice.hasPrefix("```")) || (firstByte == 0x7E && slice.hasPrefix("~~~")) { continue }
            if firstByte == 0x23 { slice = NotificationBannerFastPath.stripHeading(slice) }
            if let b = slice.utf8.first, b == 0x3E { slice = NotificationBannerFastPath.stripQuote(slice) }
            var line: String
            var hasInlineTrigger = false
            var hasBracket = false
            var hasBang = false
            var hasStar = false
            var hasUnderscore = false
            var hasTilde = false
            var hasBacktick = false
            var isPureASCII = true
            var hasLineBreakControl = false
            if let b = slice.utf8.first, b == 0x2D || b == 0x2A || b == 0x2B,
               let bulleted = NotificationBannerFastPath.replaceBullet(slice) {
                line = bulleted
            } else {
                line = ""
            }
            @inline(__always) func classify(_ b: UInt8) {
                if b >= 0x80 { isPureASCII = false }
                else if b == 0x0D || b == 0x0B || b == 0x0C { hasLineBreakControl = true }
                else if b == 0x5B { hasBracket = true; hasInlineTrigger = true }
                else if b == 0x21 { hasBang = true }
                else if b == 0x2A { hasStar = true; hasInlineTrigger = true }
                else if b == 0x5F { hasUnderscore = true; hasInlineTrigger = true }
                else if b == 0x7E { hasTilde = true; hasInlineTrigger = true }
                else if b == 0x60 { hasBacktick = true; hasInlineTrigger = true }
            }
            if !line.isEmpty {
                let scanSource = line.utf8
                var idx = scanSource.count >= 4 ? scanSource.index(scanSource.startIndex, offsetBy: 4) : scanSource.startIndex
                while idx < scanSource.endIndex {
                    classify(scanSource[idx])
                    scanSource.formIndex(after: &idx)
                }
            } else {
                for b in slice.utf8 { classify(b) }
            }

            if !hasInlineTrigger {
                let finalSlice = line.isEmpty
                    ? NotificationBannerFastPath.trimWhitespaces(slice)
                    : NotificationBannerFastPath.trimWhitespaces(Substring(line))
                if !finalSlice.isEmpty {
                    let s = String(finalSlice)
                    totalChars += s.count + (lines.isEmpty ? 0 : 1)
                    lines.append(s)
                    if totalChars > maxBodyCharacters { break }
                }
                continue
            }

            if line.isEmpty { line = String(slice) }
            let fastEmphasis = isPureASCII && !hasLineBreakControl
            var working = Array(line.utf8)
            var prefixBytes: [UInt8] = []
            if fastEmphasis && working.count >= 4 && working[0] == 0xE2 && working[1] == 0x80 && working[2] == 0xA2 && working[3] == 0x20 {
                prefixBytes = [0xE2, 0x80, 0xA2, 0x20]
                working.removeFirst(4)
            }
            if hasBracket {
                if hasBang { working = NotificationBannerFastPath.stripImages(working) }
                working = NotificationBannerFastPath.stripLinks(working)
            }
            if hasStar || hasUnderscore {
                if fastEmphasis {
                    working = NotificationBannerFastPath.stripBoldASCII(working)
                    if hasStar && working.contains(0x2A) {
                        working = NotificationBannerFastPath.stripItalicASCII(working)
                    }
                    if hasTilde && working.contains(0x7E) {
                        working = NotificationBannerFastPath.stripStrikeNoLineBreaks(working)
                    }
                    if hasBacktick { working.removeAll(where: { $0 == 0x60 }) }
                    if !prefixBytes.isEmpty { working = prefixBytes + working }
                    line = String(decoding: working, as: UTF8.self)
                } else {
                    if !prefixBytes.isEmpty { working = prefixBytes + working }
                    line = String(decoding: working, as: UTF8.self)
                    Self.replace(&line, with: Self.boldRegex, template: "$2")
                    if line.utf8.contains(0x2A) { Self.replace(&line, with: Self.italicRegex, template: "$1$2") }
                    if hasTilde && line.utf8.contains(0x7E) { Self.replace(&line, with: Self.strikeRegex, template: "$1") }
                    if hasBacktick && line.utf8.contains(0x60) {
                        line = String(decoding: line.utf8.filter { $0 != 0x60 }, as: UTF8.self)
                    }
                }
            } else {
                if hasTilde && working.contains(0x7E) {
                    if isPureASCII && !hasLineBreakControl {
                        working = NotificationBannerFastPath.stripStrikeNoLineBreaks(working)
                    } else {
                        if !prefixBytes.isEmpty { working = prefixBytes + working; prefixBytes = [] }
                        line = String(decoding: working, as: UTF8.self)
                        Self.replace(&line, with: Self.strikeRegex, template: "$1")
                        working = Array(line.utf8)
                    }
                }
                if hasBacktick { working.removeAll(where: { $0 == 0x60 }) }
                if !prefixBytes.isEmpty { working = prefixBytes + working }
                line = String(decoding: working, as: UTF8.self)
            }
            line = String(NotificationBannerFastPath.trimWhitespaces(Substring(line)))
            if !line.isEmpty {
                totalChars += line.count + (lines.isEmpty ? 0 : 1); lines.append(line)
                if totalChars > maxBodyCharacters { break }
            }
        }
        return clip(lines.joined(separator: "\n"), to: maxBodyCharacters, onWord: true)
    }

    /// `text` cut to `limit` characters with "…" (the ellipsis counts), on the last space
    /// within the final 30 characters when `onWord`.
    private func clip(_ text: String, to limit: Int, onWord: Bool = false) -> String {
        guard limit > 1 else { return text }
        // Fast reject: character count is always <= utf8.count.
        if text.utf8.count <= limit { return text }
        guard text.count > limit else { return text }
        var cut = text.prefix(limit - 1)
        if onWord, let space = cut.lastIndex(where: \.isWhitespace), cut.distance(from: space, to: cut.endIndex) < 30 {
            cut = cut[..<space]
        }
        return NotificationBannerFastPath.trimWhitespacesAndNewlines(cut) + "…"
    }

    package init(maxBodyCharacters: Int = 240, maxNameCharacters: Int = 40) {
        self.maxBodyCharacters = maxBodyCharacters
        self.maxNameCharacters = maxNameCharacters
    }
}

/// `text` without surrounding whitespace, nil when nothing is left.
private nonisolated func nonEmpty(_ text: String) -> String? {
    let trimmed = NotificationBannerFastPath.trimWhitespacesAndNewlines(text)
    return trimmed.isEmpty ? nil : trimmed
}
