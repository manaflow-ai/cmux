public import Foundation; public import CmuxNextCompat

/// The staged update's top changes for the "Update ready" popover and card
/// (cx-ncc.45.5, Lawrence 2026-10-11: "hint at the new stuff, not just link
/// to release notes"). Data only: the whats-new-design lane draws it in React
/// from this value's JSON. Contract: plans in .cmux-scratch/hq-ff/updates/
/// highlights-contract.md (fields, fallback order).
///
/// Built from what is already on disk once the update is staged (the signed
/// release notes fetched and verified at staging, else the appcast item), so
/// it needs no network and no restart.
nonisolated public struct UpdateHighlights: Codable, Equatable, Sendable {
    /// Which data filled ``items`` (the first one with at least one item).
    public enum Source: String, Codable, Sendable {
        case whatsNew, highlights, summary, appcast, none
    }

    public enum Category: String, Codable, Sendable {
        case new, improved, fixed, security
    }

    public struct Item: Codable, Equatable, Sendable {
        public var id: String
        /// Short title, already localized.
        public var title: String
        /// One line, already localized; nil when the source has none.
        public var summary: String?
        public var category: Category
        /// An SF Symbol the source names; never required.
        public var symbol: String?
        /// Optional pull request for the shared PR chip.
        public var pr: URL?

        public init(id: String, title: String, summary: String?, category: Category, symbol: String? = nil, pr: URL? = nil) {
            self.id = id
            self.title = title
            self.summary = summary
            self.category = category
            self.symbol = symbol
            self.pr = pr
        }
    }

    /// The span "See all changes" opens.
    public struct Changelog: Codable, Equatable, Sendable {
        public var from: String
        public var to: String

        public init(from: String, to: String) {
            self.from = from
            self.to = to
        }
    }

    /// Shown at most.
    public static let shownItems = 3

    public var version: String
    public var build: String
    public var fromVersion: String
    public var fromBuild: String
    /// Build date, "YYYY-MM-DD".
    public var date: String?
    /// When the build was made, an ISO 8601 instant: the notes' `builtAt`, else the appcast item's
    /// date when it has a time of day (Leo 2026-10-26: "it just says updated to nightly, but that
    /// doesn't mean anything"). The card shows it in the person's time zone. Nil when only the day is known.
    public var builtAt: String?
    /// The commit the build was cut from (the notes' `head`); the card names the build by it.
    public var head: String?
    /// Builds taken off the feed (its `pulled.json`): the card does not count them as newer.
    public var pulled: [String]?
    public var source: Source
    /// The language the strings resolved to (Apple code).
    public var language: String
    public var items: [Item]
    /// Changes not in ``items``.
    public var moreCount: Int
    /// Every change after ``items``, in display order: the update-ready popover scrolls to the
    /// whole list (2026-10-20). Nil in a record saved before this field existed.
    public var rest: [Item]?
    public var changelog: Changelog
    /// "What's in this build": the PRs merged after the installed build through this one, by
    /// area (the popover's disclosure). Nil when the feed lists none or before they load.
    public var pullRequests: BuildPullRequests?

    /// Picks the first source with at least one item: the notes' What's New
    /// document, their highlights, their summary, then the appcast lines.
    /// `languages` is the person's preference order.
    public init(version: String, build: String, fromVersion: String, fromBuild: String, notes: ReleaseNotes?,
                appcast: UpdateChangelog?, languages: [String] = Locale.preferredLanguages) {
        self.version = version
        self.build = build
        self.fromVersion = fromVersion
        self.fromBuild = fromBuild
        date = notes?.date ?? appcast?.date.map { Self.day($0) }
        builtAt = notes?.builtAt ?? appcast?.date.flatMap(Self.instant)
        head = notes?.head
        changelog = Changelog(from: fromVersion, to: version)
        let (source, language, all) = Self.pick(notes: notes, appcast: appcast, languages: languages)
        self.source = source
        self.language = language
        items = Array(all.prefix(Self.shownItems))
        moreCount = max(0, all.count - Self.shownItems)
        rest = Array(all.dropFirst(Self.shownItems))
    }

    private static func categoryRank(_ category: WhatsNewDocument.Category) -> Int {
        switch category {
        case .new: 0
        case .improved: 1
        case .fixed: 2
        case .security: 3
        }
    }

    static func pick(notes: ReleaseNotes?, appcast: UpdateChangelog?, languages: [String]) -> (Source, String, [Item]) {
        if let document = notes?.whatsNew, !document.entries.isEmpty {
            let entries = document.entries.sorted { Self.categoryRank($0.category) < Self.categoryRank($1.category) }
            let items = entries.map { entry in
                Item(id: entry.id, title: entry.title.resolved(for: languages),
                     summary: Self.oneLine(entry.summary.resolved(for: languages)), category: Category(entry.category), pr: entry.pr)
            }
            return (.whatsNew, Self.language(of: document.entries.first?.title, for: languages), items)
        }
        if let highlights = notes?.highlights, !highlights.isEmpty {
            return (.highlights, "en", highlights.map { Item(id: $0.id, title: $0.title, summary: Self.oneLine($0.body), category: .new) })
        }
        if let summary = notes?.summary, !summary.isEmpty {
            let items = summary.enumerated().map { index, line in
                let description = line.description.map(UpdatedCardWordingFastPath.trim)
                return Item(id: "summary-\(index)", title: line.title,
                            summary: description?.isEmpty == false ? description : nil,
                            category: Category(group: line.group))
            }
            return (.summary, "en", items)
        }
        if let lines = appcast?.lines, !lines.isEmpty {
            let items = lines.enumerated().map { index, line -> Item in
                let (category, title) = Self.categorized(line)
                return Item(id: "appcast-\(index)", title: title, summary: nil, category: category)
            }
            return (.appcast, "en", items)
        }
        return (.none, "en", [])
    }

    /// "New: X" / "Fixed: X" / "Changed: X" as written in the appcast.
    static func categorized(_ line: String) -> (Category, String) {
        if line.hasPrefix("New:") {
            return (.new, String(UpdatedCardWordingFastPath.trimSpaces(line[line.utf8.index(line.startIndex, offsetBy: 4)...])))
        }
        if line.hasPrefix("Fixed:") {
            return (.fixed, String(UpdatedCardWordingFastPath.trimSpaces(line[line.utf8.index(line.startIndex, offsetBy: 6)...])))
        }
        if line.hasPrefix("Changed:") {
            return (.improved, String(UpdatedCardWordingFastPath.trimSpaces(line[line.utf8.index(line.startIndex, offsetBy: 8)...])))
        }
        if line.hasPrefix("Improved:") {
            return (.improved, String(UpdatedCardWordingFastPath.trimSpaces(line[line.utf8.index(line.startIndex, offsetBy: 9)...])))
        }
        return (.improved, line)
    }

    /// The first line, trimmed; nil when empty.
    static func oneLine(_ text: String) -> String? {
        let utf8 = text.utf8
        var i = utf8.startIndex
        var hasNonASCII = false
        while i < utf8.endIndex {
            let b = utf8[i]
            if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                utf8.formIndex(after: &i)
            } else if b >= 0x80 {
                hasNonASCII = true
                break
            } else {
                break
            }
        }
        if !hasNonASCII {
            guard i < utf8.endIndex else { return nil }
            let start = i
            while i < utf8.endIndex {
                let b = utf8[i]
                if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C { break }
                if b >= 0x80 { hasNonASCII = true; break }
                utf8.formIndex(after: &i)
            }
            if !hasNonASCII {
                let trimmed = UpdatedCardWordingFastPath.trimSpaces(text[start..<i])
                return trimmed.isEmpty ? nil : String(trimmed)
            }
        }
        let line = text.split(whereSeparator: \.isNewline).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return line.isEmpty ? nil : line
    }

    /// The first of `languages` the text carries, else English.
    static func language(of text: WhatsNewText?, for languages: [String]) -> String {
        guard let text else { return "en" }
        for language in languages {
            for candidate in WhatsNewText.candidates(language) where !(text.values[candidate] ?? "").isEmpty {
                return candidate
            }
        }
        return "en"
    }

    /// "2026-10-26T19:38:52Z"; nil for midnight UTC, which is a day the notes gave
    /// (``UpdateChangelog/init(notes:version:)``), not a time. A saved record does not say which
    /// it was, and a day shown as a time would read as the evening before west of UTC; an
    /// appcast time of exactly 00:00:00 only falls back to its day.
    static func instant(_ date: Date) -> String? {
        let ts = date.timeIntervalSince1970
        if ts.isFinite && ts >= -11_676_096_000.0 && ts < 253_402_300_800.0 {
            let sec = Int64(floor(ts))
            let days = sec >= 0 ? (sec / 86_400) : ((sec - 86_399) / 86_400)
            let sod = Int(sec - days * 86_400)
            if sod == 0 { return nil }
            let (y, m, d) = Self.civilFromDays(days)
            let hour = sod / 3600
            let rem = sod - hour * 3600
            let minute = rem / 60
            let second = rem - minute * 60
            return String(unsafeUninitializedCapacity: 20) { buf in
                buf[0] = UInt8(0x30 + (y / 1000) % 10)
                buf[1] = UInt8(0x30 + (y / 100) % 10)
                buf[2] = UInt8(0x30 + (y / 10) % 10)
                buf[3] = UInt8(0x30 + y % 10)
                buf[4] = 0x2D
                buf[5] = UInt8(0x30 + m / 10)
                buf[6] = UInt8(0x30 + m % 10)
                buf[7] = 0x2D
                buf[8] = UInt8(0x30 + d / 10)
                buf[9] = UInt8(0x30 + d % 10)
                buf[10] = 0x54
                buf[11] = UInt8(0x30 + hour / 10)
                buf[12] = UInt8(0x30 + hour % 10)
                buf[13] = 0x3A
                buf[14] = UInt8(0x30 + minute / 10)
                buf[15] = UInt8(0x30 + minute % 10)
                buf[16] = 0x3A
                buf[17] = UInt8(0x30 + second / 10)
                buf[18] = UInt8(0x30 + second % 10)
                buf[19] = 0x5A
                return 20
            }
        }
        let text = date.formatted(.iso8601)
        return text.hasSuffix("T00:00:00Z") ? nil : text
    }

    private static let makeDayFormatter: @Sendable () -> DateFormatter = {
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"; return f
    }

    static func day(_ date: Date) -> String {
        let ts = date.timeIntervalSince1970
        if ts.isFinite && ts >= -11_676_096_000.0 && ts < 253_402_300_800.0 {
            let sec = Int64(floor(ts))
            let days = sec >= 0 ? (sec / 86_400) : ((sec - 86_399) / 86_400)
            let (y, m, d) = Self.civilFromDays(days)
            return String(unsafeUninitializedCapacity: 10) { buf in
                buf[0] = UInt8(0x30 + (y / 1000) % 10)
                buf[1] = UInt8(0x30 + (y / 100) % 10)
                buf[2] = UInt8(0x30 + (y / 10) % 10)
                buf[3] = UInt8(0x30 + y % 10)
                buf[4] = 0x2D
                buf[5] = UInt8(0x30 + m / 10)
                buf[6] = UInt8(0x30 + m % 10)
                buf[7] = 0x2D
                buf[8] = UInt8(0x30 + d / 10)
                buf[9] = UInt8(0x30 + d % 10)
                return 10
            }
        }
        let dict = Thread.current.threadDictionary, key = "cmux.UpdateHighlights.day"
        let formatter = (dict[key] as? DateFormatter) ?? { let f = makeDayFormatter(); dict[key] = f; return f }()
        return formatter.string(from: date)
    }

    @inline(__always)
    private static func civilFromDays(_ z: Int64) -> (year: Int, month: Int, day: Int) {
        let zShift = z + 719_468
        let era = (zShift >= 0 ? zShift : zShift - 146_096) / 146_097
        let doe = zShift - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        let y0 = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = Int(doy - (153 * mp + 2) / 5 + 1)
        let month = Int(mp + (mp < 10 ? 3 : -9))
        let year = Int(y0) + (month <= 2 ? 1 : 0)
        return (year, month, day)
    }
}

nonisolated extension UpdateHighlights.Category {
    init(_ category: WhatsNewDocument.Category) {
        switch category {
        case .new: self = .new
        case .improved: self = .improved
        case .fixed: self = .fixed
        case .security: self = .security
        }
    }

    /// A release-notes summary group (`new`, `fixed`, `changed`).
    init(group: String) {
        switch group {
        case "new": self = .new
        case "fixed": self = .fixed
        default: self = .improved
        }
    }
}
