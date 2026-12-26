public import Foundation

/// What a found or staged update says about itself on the update cards
/// (Lawrence 2026-10-10: "we need more details here like changelog stuff"):
/// a short version, the build date, and the first lines of its changelog.
/// The lines come from the appcast item's `<description>` (nightly-next
/// writes "New: …" lines there) or from the build's signed release notes.
/// Codable: What's New persists the staged changelog across the update
/// relaunch (cx-ncc.45).
nonisolated public struct UpdateChangelog: Codable, Equatable, Sendable {
    /// Lines the cards show.
    public static let shownLines = 3

    public var version: String?
    public var date: Date?
    public var lines: [String]

    public init(version: String?, date: Date?, lines: [String]) {
        self.version = version
        self.date = date
        self.lines = Array(lines.prefix(Self.shownLines))
    }

    /// From an appcast item's description (plain text or simple HTML).
    public init(version: String?, date: Date?, description: String?) {
        self.init(version: version, date: date, lines: Self.lines(description))
    }

    /// From a build's signed release notes: its summary, else nothing.
    public init(notes: ReleaseNotes, version: String?) {
        let lines = (notes.summary ?? []).map { "\(Self.groupTitle($0.group)): \($0.title)" }
        self.init(version: version ?? notes.shortVersion, date: Self.day(notes.date), lines: lines)
    }

    /// The detail line: "1.0.0 nightly 3801702 · Oct 10, 2026", or the
    /// version alone without a date; nil without either.
    public var detail: String? {
        let short = version.map(Self.shortVersion)
        let day = date?.formatted(date: .abbreviated, time: .omitted)
        switch (short, day) {
        case let (short?, day?): return UpdaterStrings.versionDate(short, day)
        case let (short?, nil): return short
        case let (nil, day?): return day
        case (nil, nil): return nil
        }
    }

    /// The staged update card's line (Leo 2026-10-13): "nightly 3845050 · Oct 13", short enough
    /// that it never truncates in a sidebar at its default width. The card's popover names the
    /// full build ("1.0.0-nightly.3845050428001").
    public var cardDetail: String? {
        let short = version.map(Self.cardVersion)
        let day = date?.formatted(.dateTime.month(.abbreviated).day())
        switch (short, day) {
        case let (short?, day?): return UpdaterStrings.versionDate(short, day)
        case let (short?, nil): return short
        case let (nil, day?): return day
        case (nil, nil): return nil
        }
    }

    /// "1.0.0-nightly.3845050428001" reads "nightly 3845050" (the channel and the build tell
    /// nightlies apart; every one is 1.0.0). Any other version reads as ``shortVersion(_:)``:
    /// "1.0.1", "1.0.1 beta 3".
    public static func cardVersion(_ version: String) -> String {
        let short = shortVersion(version)
        let words = short.split(separator: " ", maxSplits: 1)
        guard words.count == 2, words[1].hasPrefix("nightly ") else { return short }
        return String(words[1])
    }

    /// "1.0.0-nightly.3801702344901" reads "1.0.0 nightly 3801702": the
    /// run number's first 7 digits are enough to tell builds apart.
    public static func shortVersion(_ version: String) -> String {
        let parts = version.split(separator: "-", maxSplits: 1)
        guard parts.count == 2 else { return version }
        let channel = parts[1].split(separator: ".", maxSplits: 1)
        guard channel.count == 2, channel[1].allSatisfy(\.isNumber) else { return version }
        return "\(parts[0]) \(channel[0]) \(channel[1].prefix(7))"
    }

    private static let lineBreakTagRegex = try? NSRegularExpression(pattern: "<br\\s*/?>|</p>|</li>")
    private static let htmlTagRegex = try? NSRegularExpression(pattern: "<[^>]+>")
    private static let listMarkerCharacters = CharacterSet(charactersIn: "-•* ")

    /// Non-empty lines of a description, markup and list markers removed.
    static func lines(_ description: String?) -> [String] {
        guard let description, !description.isEmpty else { return [] }
        if let fast = description.utf8.withContiguousStorageIfAvailable({ Self.linesFast($0) }) {
            if let fast { return fast }
        } else {
            let bytes = Array(description.utf8)
            if let fast = bytes.withUnsafeBufferPointer({ Self.linesFast($0) }) { return fast }
        }
        let withNewlines = lineBreakTagRegex?.stringByReplacingMatches(
            in: description, range: NSRange(description.startIndex..., in: description), withTemplate: "\n") ?? description
        let plain = htmlTagRegex?.stringByReplacingMatches(
            in: withNewlines, range: NSRange(withNewlines.startIndex..., in: withNewlines), withTemplate: "") ?? withNewlines
        return plain.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: listMarkerCharacters) }
            .filter { !$0.isEmpty }
    }

    /// Single-pass UTF-8 HTML break/tag stripper and two-stage line trimmer.
    /// Returns `nil` to fall back to ICU regexes only on nested `<` inside a tag or non-ASCII whitespace/newlines.
    private static func linesFast(_ bytes: UnsafeBufferPointer<UInt8>) -> [String]? {
        let n = bytes.count
        var hasLT = false
        for i in 0..<n {
            let b = bytes[i]
            if b == 0x3C { hasLT = true }
            else if b >= 0x80 {
                // Allow UTF-8 bullet '•' (E2 80 A2); fall back on other non-ASCII bytes that could be Unicode whitespace/newline.
                if b == 0xE2 && i + 2 < n && bytes[i + 1] == 0x80 && bytes[i + 2] == 0xA2 { continue }
                if b == 0x80 || b == 0xA2 { continue }
                // Non-ASCII bytes inside normal text (like curly quotes or emoji) are fine as long as
                // they are not Unicode whitespace/newline (C2 85, C2 A0, E1 9A 80, E2 80 80..8A/A8/A9/AF, E2 81 9F, E3 80 80).
                if b == 0xC2 || b == 0xE1 || b == 0xE2 || b == 0xE3 { return nil }
            }
        }
        if !hasLT {
            return splitAndTrimLines(bytes)
        }
        var stripped: [UInt8] = []
        stripped.reserveCapacity(n)
        var i = 0
        while i < n {
            let b = bytes[i]
            if b != 0x3C {
                stripped.append(b)
                i += 1
                continue
            }
            // Check </p> or </li>
            if i + 3 < n && bytes[i + 1] == 0x2F && bytes[i + 2] == 0x70 && bytes[i + 3] == 0x3E {
                stripped.append(0x0A)
                i += 4
                continue
            }
            if i + 4 < n && bytes[i + 1] == 0x2F && bytes[i + 2] == 0x6C && bytes[i + 3] == 0x69 && bytes[i + 4] == 0x3E {
                stripped.append(0x0A)
                i += 5
                continue
            }
            // Check <br\s*/?>
            if i + 3 < n && bytes[i + 1] == 0x62 && bytes[i + 2] == 0x72 {
                var k = i + 3
                while k < n {
                    let c = bytes[k]
                    if c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0x0B || c == 0x0C { k += 1 }
                    else { break }
                }
                if k < n && bytes[k] == 0x2F { k += 1 }
                if k < n && bytes[k] == 0x3E {
                    stripped.append(0x0A)
                    i = k + 1
                    continue
                }
            }
            // General <[^>]+> tag: find next '>'
            var close = i + 1
            var nestedLT = false
            while close < n && bytes[close] != 0x3E {
                if bytes[close] == 0x3C { nestedLT = true }
                close += 1
            }
            if close < n {
                if close == i + 1 {
                    // Empty "<>" is not matched by <[^>]+>
                    stripped.append(0x3C)
                    stripped.append(0x3E)
                    i = close + 1
                } else if nestedLT {
                    return nil
                } else {
                    i = close + 1
                }
            } else {
                stripped.append(0x3C)
                i += 1
            }
        }
        return stripped.withUnsafeBufferPointer { splitAndTrimLines($0) }
    }

    private static func splitAndTrimLines(_ bytes: UnsafeBufferPointer<UInt8>) -> [String] {
        let n = bytes.count
        var out: [String] = []
        var lineStart = 0
        var idx = 0
        while idx <= n {
            let isEnd = idx == n
            let isNL = !isEnd && (bytes[idx] == 0x0A || bytes[idx] == 0x0D || bytes[idx] == 0x0B || bytes[idx] == 0x0C)
            if isEnd || isNL {
                if idx > lineStart {
                    var s = lineStart
                    var e = idx
                    // Stage 1: trim ASCII .whitespaces (' ', '\t')
                    while s < e && (bytes[s] == 0x20 || bytes[s] == 0x09) { s += 1 }
                    while e > s && (bytes[e - 1] == 0x20 || bytes[e - 1] == 0x09) { e -= 1 }
                    // Stage 2: trim listMarkerCharacters ('-', '*', ' ', '•' = E2 80 A2)
                    while s < e {
                        let c = bytes[s]
                        if c == 0x2D || c == 0x2A || c == 0x20 { s += 1 }
                        else if c == 0xE2 && s + 2 < e && bytes[s + 1] == 0x80 && bytes[s + 2] == 0xA2 { s += 3 }
                        else { break }
                    }
                    while e > s {
                        let c = bytes[e - 1]
                        if c == 0x2D || c == 0x2A || c == 0x20 { e -= 1 }
                        else if c == 0xA2 && e >= s + 3 && bytes[e - 3] == 0xE2 && bytes[e - 2] == 0x80 { e -= 3 }
                        else { break }
                    }
                    if s < e, let base = bytes.baseAddress {
                        out.append(String(decoding: UnsafeBufferPointer(start: base.advanced(by: s), count: e - s), as: UTF8.self))
                    }
                }
                lineStart = idx + 1
            }
            idx += 1
        }
        return out
    }

    static func groupTitle(_ group: String) -> String {
        switch group {
        case "new": UpdaterStrings.changelogNew
        case "fixed": UpdaterStrings.changelogFixed
        default: UpdaterStrings.changelogChanged
        }
    }

    /// "2026-10-10" as a date.
    static func day(_ text: String) -> Date? {
        UpdaterCivilTime(utcDay: text)?.date
    }
}
