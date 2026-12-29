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
        let utf8 = short.utf8
        var i = utf8.startIndex
        while i < utf8.endIndex && utf8[i] == 0x20 { utf8.formIndex(after: &i) }
        guard i < utf8.endIndex else { return short }
        while i < utf8.endIndex && utf8[i] != 0x20 { utf8.formIndex(after: &i) }
        while i < utf8.endIndex && utf8[i] == 0x20 { utf8.formIndex(after: &i) }
        guard i < utf8.endIndex else { return short }
        let rest = short[i...]
        guard rest.hasPrefix("nightly ") else { return short }
        return String(rest)
    }

    /// "1.0.0-nightly.3801702344901" reads "1.0.0 nightly 3801702": the
    /// run number's first 7 digits are enough to tell builds apart.
    public static func shortVersion(_ version: String) -> String {
        guard let (p0, p1) = Self.splitOnceOmittingEmpty(Substring(version), separator: 0x2D),
              let (c0, c1) = Self.splitOnceOmittingEmpty(p1, separator: 0x2E) else { return version }
        var isAllASCII = true
        for b in c1.utf8 {
            if b >= 0x80 { isAllASCII = false; break }
            if b < 0x30 || b > 0x39 { return version }
        }
        if !isAllASCII && !c1.allSatisfy(\.isNumber) { return version }
        let run: Substring
        if isAllASCII && c1.utf8.count > 7 {
            run = c1[..<c1.utf8.index(c1.startIndex, offsetBy: 7)]
        } else {
            run = c1.prefix(7)
        }
        var out = ""
        out.reserveCapacity(p0.utf8.count + c0.utf8.count + run.utf8.count + 2)
        out.append(contentsOf: p0)
        out.append(" ")
        out.append(contentsOf: c0)
        out.append(" ")
        out.append(contentsOf: run)
        return out
    }

    /// Matches `slice.split(separator: sep, maxSplits: 1, omittingEmptySubsequences: true)` returning 2 slices.
    private static func splitOnceOmittingEmpty(_ slice: Substring, separator: UInt8) -> (Substring, Substring)? {
        let utf8 = slice.utf8
        var i = utf8.startIndex
        while i < utf8.endIndex && utf8[i] == separator { utf8.formIndex(after: &i) }
        let start0 = i
        while i < utf8.endIndex && utf8[i] != separator { utf8.formIndex(after: &i) }
        guard i > start0 && i < utf8.endIndex else { return nil }
        let end0 = i
        let afterSep = utf8.index(after: i)
        guard afterSep < utf8.endIndex else { return nil }
        // If only separators remain, omittingEmptySubsequences produces a single slice.
        var check = afterSep
        while check < utf8.endIndex && utf8[check] == separator { utf8.formIndex(after: &check) }
        guard check < utf8.endIndex else { return nil }
        return (slice[start0..<end0], slice[afterSep..<utf8.endIndex])
    }

    /// Non-empty lines of a description, markup and list markers removed.
    static func lines(_ description: String?) -> [String] {
        guard let description else { return [] }
        let plain: String
        if description.utf8.contains(0x3C) {
            plain = Self.stripHTMLMarkup(description)
        } else {
            plain = description
        }
        var result: [String] = []
        let utf8 = plain.utf8
        var hasNonASCII = false
        for b in utf8 where b >= 0x80 { hasNonASCII = true; break }

        if !hasNonASCII {
            var i = utf8.startIndex
            while i < utf8.endIndex {
                while i < utf8.endIndex && Self.isASCIINewline(utf8[i]) { utf8.formIndex(after: &i) }
                if i == utf8.endIndex { break }
                let lineStart = i
                while i < utf8.endIndex && !Self.isASCIINewline(utf8[i]) { utf8.formIndex(after: &i) }
                let trimmed = Self.trimLineASCII(plain[lineStart..<i])
                if !trimmed.isEmpty { result.append(String(trimmed)) }
            }
            return result
        }

        for rawLine in plain.split(whereSeparator: \.isNewline) {
            let trimmed = Self.trimLineUnicode(rawLine)
            if !trimmed.isEmpty { result.append(trimmed) }
        }
        return result
    }

    @inline(__always)
    private static func isASCIINewline(_ b: UInt8) -> Bool {
        b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || (b >= 0x09 && b <= 0x0D)
    }

    /// Replaces `<br\s*/?>|</p>|</li>` with `\n`, then strips `<[^>]+>` in pure UTF-8 bytes.
    private static func stripHTMLMarkup(_ text: String) -> String {
        let bytes = Array(text.utf8)
        let n = bytes.count
        var pass1: [UInt8] = []
        pass1.reserveCapacity(n)
        var i = 0
        var hasNonBreakTag = false
        var nestedOpen = false
        while i < n {
            if bytes[i] == 0x3C {
                // Check `</p>` (4 bytes) or `</li>` (5 bytes).
                if i + 3 < n && bytes[i + 1] == 0x2F && bytes[i + 2] == 0x70 && bytes[i + 3] == 0x3E {
                    pass1.append(0x0A)
                    i += 4
                    continue
                }
                if i + 4 < n && bytes[i + 1] == 0x2F && bytes[i + 2] == 0x6C && bytes[i + 3] == 0x69 && bytes[i + 4] == 0x3E {
                    pass1.append(0x0A)
                    i += 5
                    continue
                }
                // Check `<br\s*/?>`.
                if i + 3 < n && bytes[i + 1] == 0x62 && bytes[i + 2] == 0x72 {
                    var j = i + 3
                    while j < n && isASCIIWhitespace(bytes[j]) { j += 1 }
                    if j < n && bytes[j] >= 0x80 {
                        // Rare non-ASCII whitespace inside `<br ...>` — handle unicode `\s`.
                        let s = String(decoding: bytes[j..<n], as: UTF8.self)
                        var idx = s.startIndex
                        while idx < s.endIndex && CharacterSet.whitespacesAndNewlines.contains(s.unicodeScalars[idx]) {
                            s.unicodeScalars.formIndex(after: &idx)
                        }
                        j += s.utf8.distance(from: s.startIndex, to: idx)
                    }
                    if j < n && bytes[j] == 0x2F { j += 1 }
                    if j < n && bytes[j] == 0x3E {
                        pass1.append(0x0A)
                        i = j + 1
                        continue
                    }
                }
                hasNonBreakTag = true
                // Check if another `<` occurs before `>` (if not, we still handle via pass2 below).
                if !nestedOpen {
                    var scan = i + 1
                    while scan < n && bytes[scan] != 0x3E {
                        if bytes[scan] == 0x3C { nestedOpen = true; break }
                        scan += 1
                    }
                }
            }
            pass1.append(bytes[i])
            i += 1
        }
        guard hasNonBreakTag else { return String(decoding: pass1, as: UTF8.self) }
        // Pass 2: strip `<[^>]+>` (at least 1 non-`>` byte between `<` and `>`).
        let m = pass1.count
        var pass2: [UInt8] = []
        pass2.reserveCapacity(m)
        var k = 0
        while k < m {
            if pass1[k] == 0x3C {
                var close = k + 1
                while close < m && pass1[close] != 0x3E { close += 1 }
                if close < m && close > k + 1 {
                    k = close + 1
                    continue
                }
            }
            pass2.append(pass1[k])
            k += 1
        }
        return String(decoding: pass2, as: UTF8.self)
    }

    /// Trims `.whitespaces`, then `CharacterSet(charactersIn: "-•* ")` on a pure ASCII line.
    private static func trimLineASCII(_ slice: Substring) -> Substring {
        let utf8 = slice.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end && (utf8[start] == 0x20 || utf8[start] == 0x09) { utf8.formIndex(after: &start) }
        while end > start {
            let prev = utf8.index(before: end)
            if utf8[prev] == 0x20 || utf8[prev] == 0x09 { end = prev } else { break }
        }
        while start < end {
            let b = utf8[start]
            if b == 0x2D || b == 0x2A || b == 0x20 { utf8.formIndex(after: &start) } else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x2D || b == 0x2A || b == 0x20 { end = prev } else { break }
        }
        return slice[start..<end]
    }

    private static let listMarkerCharacters = CharacterSet(charactersIn: "-•* ")

    private static func trimLineUnicode(_ slice: Substring) -> String {
        let utf8 = slice.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        var fallback = false
        while start < end {
            let b = utf8[start]
            if b == 0x20 || b == 0x09 { utf8.formIndex(after: &start) }
            else if b >= 0x80 { fallback = true; break }
            else { break }
        }
        if !fallback {
            while end > start {
                let prev = utf8.index(before: end)
                let b = utf8[prev]
                if b == 0x20 || b == 0x09 { end = prev }
                else if b >= 0x80 { fallback = true; break }
                else { break }
            }
        }
        if fallback {
            return slice.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: listMarkerCharacters)
        }
        // Step 2: strip leading/trailing `-`, `*`, ` `, and `•` (E2 80 A2).
        while start < end {
            let b = utf8[start]
            if b == 0x2D || b == 0x2A || b == 0x20 {
                utf8.formIndex(after: &start)
            } else if b == 0xE2 {
                let s1 = utf8.index(after: start)
                if s1 < end && utf8[s1] == 0x80 {
                    let s2 = utf8.index(after: s1)
                    if s2 < end && utf8[s2] == 0xA2 {
                        start = utf8.index(after: s2)
                        continue
                    }
                }
                break
            } else {
                break
            }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x2D || b == 0x2A || b == 0x20 {
                end = prev
            } else if b == 0xA2 && prev > start {
                let p1 = utf8.index(before: prev)
                if utf8[p1] == 0x80 && p1 > start {
                    let p0 = utf8.index(before: p1)
                    if utf8[p0] == 0xE2 {
                        end = p0
                        continue
                    }
                }
                break
            } else {
                break
            }
        }
        return String(slice[start..<end])
    }

    static func groupTitle(_ group: String) -> String {
        switch group {
        case "new": UpdaterStrings.changelogNew
        case "fixed": UpdaterStrings.changelogFixed
        default: UpdaterStrings.changelogChanged
        }
    }

    /// "2026-10-10" as a date.
    private static let makeDayFormatter: @Sendable () -> DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"; return f
    }

    static func day(_ text: String) -> Date? {
        let utf8 = text.utf8
        if utf8.count == 10 {
            var i = utf8.startIndex
            let y0 = utf8[i]; utf8.formIndex(after: &i)
            let y1 = utf8[i]; utf8.formIndex(after: &i)
            let y2 = utf8[i]; utf8.formIndex(after: &i)
            let y3 = utf8[i]; utf8.formIndex(after: &i)
            let sep1 = utf8[i]; utf8.formIndex(after: &i)
            let m0 = utf8[i]; utf8.formIndex(after: &i)
            let m1 = utf8[i]; utf8.formIndex(after: &i)
            let sep2 = utf8[i]; utf8.formIndex(after: &i)
            let d0 = utf8[i]; utf8.formIndex(after: &i)
            let d1 = utf8[i]
            if sep1 == 0x2D && sep2 == 0x2D
                && y0 >= 0x30 && y0 <= 0x39 && y1 >= 0x30 && y1 <= 0x39
                && y2 >= 0x30 && y2 <= 0x39 && y3 >= 0x30 && y3 <= 0x39
                && m0 >= 0x30 && m0 <= 0x39 && m1 >= 0x30 && m1 <= 0x39
                && d0 >= 0x30 && d0 <= 0x39 && d1 >= 0x30 && d1 <= 0x39 {
                let year = Int(y0 &- 0x30) * 1000 + Int(y1 &- 0x30) * 100 + Int(y2 &- 0x30) * 10 + Int(y3 &- 0x30)
                let month = Int(m0 &- 0x30) * 10 + Int(m1 &- 0x30)
                let day = Int(d0 &- 0x30) * 10 + Int(d1 &- 0x30)
                if year >= 1600 {
                    guard month >= 1 && month <= 12 && day >= 1 else { return nil }
                    let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
                    let maxDay: Int
                    switch month {
                    case 1, 3, 5, 7, 8, 10, 12: maxDay = 31
                    case 4, 6, 9, 11: maxDay = 30
                    case 2: maxDay = isLeap ? 29 : 28
                    default: return nil
                    }
                    guard day <= maxDay else { return nil }
                    let yr = year - (month <= 2 ? 1 : 0)
                    let era = (yr >= 0 ? yr : yr - 399) / 400
                    let yoe = yr - era * 400
                    let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
                    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
                    let days = Int64(era * 146_097 + doe - 719_468)
                    return Date(timeIntervalSince1970: Double(days * 86_400))
                }
            }
        }
        let dict = Thread.current.threadDictionary, key = "cmux.UpdateChangelog.day"
        let formatter = (dict[key] as? DateFormatter) ?? { let f = makeDayFormatter(); dict[key] = f; return f }()
        return formatter.date(from: text)
    }
}
