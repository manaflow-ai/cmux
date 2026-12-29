public import CmuxNextCompat
public import Foundation

public typealias UpdatedCardText = CmuxNextCompat.UpdatedCardText

nonisolated extension UpdatedCardText {
    public var whatsNew: String { UpdaterStrings.text("updater.updatedCard.whatsNew", "What's New") }
    public var otherBuilds: String { UpdaterStrings.text("updater.updatedCard.otherBuilds", "Other builds") }
    public var seeAllChanges: String { UpdaterStrings.seeAllChanges }
    public var releaseNotes: String { UpdaterStrings.releaseNotes }
    public var pullRequestsTitle: String { UpdaterStrings.pullRequestsTitle }
    public var pullRequestsOther: String { UpdaterStrings.pullRequestsOther }
    /// "+3 more" for the changes past the first `shown`; nil when every change shows.
    public func more(past shown: Int) -> String? {
        let extra = max(0, changes.count - shown) + trailingMoreCount
        return extra > 0 ? UpdaterStrings.format("updater.updatedCard.more", "+%@ more", String(extra)) : nil
    }
    /// "+N more" for trailing unexpanded changes when `rest` was absent.
    public var trailingMore: String? {
        trailingMoreCount > 0 ? UpdaterStrings.format("updater.updatedCard.more", "+%@ more", String(trailingMoreCount)) : nil
    }

    /// - Parameters:
    ///   - span: the verified notes of every build the update spans, newest first
    ///     (``spanBuilds(in:of:)``); their readable changes lead, and the host's items follow each once.
    ///   - spanLoaded: the span's notes finished loading (an empty `span` then means no build to read):
    ///     the line words the span, and says "Maintenance and fixes" when nothing in it is readable.
    public init(_ highlights: UpdateHighlights, background: Bool, span: [ReleaseNotes] = [], spanLoaded: Bool = false) {
        let version = highlights.version
        let fromVersion = !highlights.fromVersion.isEmpty && highlights.fromVersion != highlights.version ? highlights.fromVersion : nil
        let shortVersion = Self.cardVersion(highlights.version)
        let shortFromVersion = fromVersion.map(Self.cardVersion)
        let nightly = Self.isNightlyVersion(highlights.version)
        let name = nightly ? UpdaterStrings.text("updater.updatedCard.nightly", "Nightly") : highlights.version
        let headline = background
            ? UpdaterStrings.format("updater.updatedCard.updatedBehind", "Updated to %@ in the background", name)
            : UpdaterStrings.format("updater.updatedCard.updatedTo", "Updated to %@", name)
        let all = highlights.items + (highlights.rest ?? [])
        let host = all.map { Change(group: $0.category.rawValue, area: Self.area($0.category), title: $0.title, summary: $0.summary, pr: $0.pr) }
        var seen = Set<String>()
        let changes = (Self.spanChanges(span) + host).filter { seen.insert($0.title.lowercased()).inserted }
        let trailingMoreCount = highlights.rest == nil ? max(0, highlights.moreCount) : 0
        let pullRequests = highlights.pullRequests
        // The React card: `span ? summarizeUpdate(span, language) : summarizeHighlights(readableUpdate(data))`.
        let useSpan = spanLoaded || !span.isEmpty
        let summary = useSpan
            ? UpdatedCardWording.summarizeUpdate(span, language: Self.spanLanguage)
            : UpdatedCardWording.summarizeHighlights(UpdatedCardWording.readableUpdate(highlights))
        let area: String?
        let line: String
        if let top = summary.rows.first, let said = top.full.first ?? top.phrases.first {
            area = UpdaterStrings.format("updater.updatedCard.areaLabel", "%@:", Self.rowLabel(top))
            line = said
        } else {
            area = nil
            line = spanLoaded
                ? UpdaterStrings.text("updater.updatedCard.maintenance", "Maintenance and fixes")
                : UpdaterStrings.text("updater.updatedCard.whatsNewInBuild", "What's new in this build")
        }
        let versionLine = highlights.date.map { UpdaterStrings.versionFrom(highlights.version, $0) } ?? highlights.version
        self.init(headline: headline, name: name, version: version, fromVersion: fromVersion,
                  shortVersion: shortVersion, shortFromVersion: shortFromVersion, area: area,
                  line: line, versionLine: versionLine, changes: changes,
                  trailingMoreCount: trailingMoreCount, pullRequests: pullRequests,
                  copied: UpdaterStrings.text("updater.updatedCard.copied", "Copied"),
                  copyVersion: UpdaterStrings.format("updater.updatedCard.copyVersion", "Copy Version %@", version))
    }

    /// Matches `^[^-]+-nightly\.\d+$` without `NSRegularExpression`.
    static func isNightlyVersion(_ version: String) -> Bool {
        let utf8 = version.utf8
        guard let dash = utf8.firstIndex(of: 0x2D), dash > utf8.startIndex else { return false }
        let rest = version[dash...]
        guard rest.hasPrefix("-nightly.") else { return false }
        let digitsStart = utf8.index(dash, offsetBy: 9)
        guard digitsStart < utf8.endIndex else { return false }
        var i = digitsStart
        while i < utf8.endIndex {
            let b = utf8[i]
            if b >= 0x30 && b <= 0x39 {
                utf8.formIndex(after: &i)
            } else if b >= 0x80 {
                return version[digitsStart...].unicodeScalars.allSatisfy { $0.properties.generalCategory == .decimalNumber }
            } else {
                return false
            }
        }
        return true
    }

    /// "1.0.0-nightly.3845050428001" reads "nightly 3845050"; any other version reads as itself.
    public static func cardVersion(_ version: String) -> String {
        let utf8 = version.utf8
        guard utf8.count >= 10 else { return version }
        var digitStart = utf8.endIndex
        while digitStart > utf8.startIndex {
            let prev = utf8.index(before: digitStart)
            let b = utf8[prev]
            if b >= 0x30 && b <= 0x39 {
                digitStart = prev
            } else if b >= 0x80 {
                // Non-ASCII decimal digits rare fallback.
                let s = version.unicodeScalars
                var si = s.endIndex
                while si > s.startIndex {
                    let sp = s.index(before: si)
                    if s[sp].properties.generalCategory == .decimalNumber { si = sp } else { break }
                }
                digitStart = si
                break
            } else {
                break
            }
        }
        guard digitStart < utf8.endIndex, utf8.distance(from: utf8.startIndex, to: digitStart) >= 9 else { return version }
        let markerStart = utf8.index(digitStart, offsetBy: -9)
        guard version[markerStart..<digitStart] == "-nightly." else { return version }
        let digits = version[digitStart...]
        return "nightly \(digits.prefix(7))"
    }

    /// The language the span's notes are read in (the React card's `strings.language`): the person's
    /// first preferred language, as ``UpdateHighlights`` resolves the host's items.
    static var spanLanguage: String { Locale.preferredLanguages.first ?? "en" }

    /// A summary row's label (UpdateSurfaces.tsx `rowLabel`): its area, else its group.
    static func rowLabel(_ row: UpdatedCardWording.Row) -> String {
        row.area.map(areaName) ?? area(row.category ?? .improved)
    }

    /// An app area's name (`updates.area.<key>` in the page's catalog).
    static func areaName(_ area: UpdatedCardWording.Area) -> String {
        switch area {
        case .sidebar: UpdaterStrings.text("updater.updatedCard.area.sidebar", "Sidebar")
        case .newTab: UpdaterStrings.text("updater.updatedCard.area.newTab", "New Tab")
        case .composer: UpdaterStrings.text("updater.updatedCard.area.composer", "Composer")
        case .cloud: UpdaterStrings.text("updater.updatedCard.area.cloud", "Cloud")
        case .agentChat: UpdaterStrings.text("updater.updatedCard.area.agentChat", "Agent Chat")
        case .home: UpdaterStrings.text("updater.updatedCard.area.home", "Home")
        case .tabs: UpdaterStrings.text("updater.updatedCard.area.tabs", "Tabs")
        case .terminal: UpdaterStrings.text("updater.updatedCard.area.terminal", "Terminal")
        case .browser: UpdaterStrings.text("updater.updatedCard.area.browser", "Browser")
        case .palette: UpdaterStrings.text("updater.updatedCard.area.palette", "Command Palette")
        case .settings: UpdaterStrings.text("updater.updatedCard.area.settings", "Settings")
        case .updates: UpdaterStrings.text("updater.updatedCard.area.updates", "Updates")
        case .keyboard: UpdaterStrings.text("updater.updatedCard.area.keyboard", "Keyboard")
        case .panes: UpdaterStrings.text("updater.updatedCard.area.panes", "Panes")
        case .windows: UpdaterStrings.text("updater.updatedCard.area.windows", "Windows")
        }
    }

    static func area(_ category: UpdateHighlights.Category) -> String {
        switch category {
        case .new: UpdaterStrings.text("updater.updatedCard.new", "New")
        case .improved: UpdaterStrings.text("updater.updatedCard.improved", "Improved")
        case .fixed: UpdaterStrings.text("updater.updatedCard.fixed", "Fixed")
        case .security: UpdaterStrings.text("updater.updatedCard.security", "Security")
        }
    }
}

nonisolated extension UpdatedCardText {
    /// The readable changes of `notes` (newest build first): a build's reviewed highlights, else its
    /// short changelog, else its commits that are not tooling; the generic "Fixes and improvements"
    /// entry stays out.
    static func spanChanges(_ notes: [ReleaseNotes]) -> [Change] {
        notes.flatMap { build -> [Change] in
            let pr = { (n: Int?) in n.flatMap { URL(string: "https://github.com/manaflow-ai/cmux/pull/\($0)") } }
            let reviewed = build.highlights.filter { !isGeneric($0.title) }
            if !reviewed.isEmpty {
                return reviewed.map { change(category(of: $0.category), title: $0.title, summary: $0.body.isEmpty ? nil : $0.body, pr: nil) }
            }
            if let summary = build.summary?.filter({ !isGeneric($0.title) }), !summary.isEmpty {
                return summary.map { change(category(of: $0.group), title: $0.title, summary: $0.description, pr: nil) }
            }
            return build.changeItems.filter { $0.isInternal != true && !isGeneric($0.title) }.map { item in
                let u = item.title.utf8
                let isFix: Bool
                if u.count >= 3 {
                    var i = u.startIndex
                    let b0 = u[i] | 0x20; u.formIndex(after: &i)
                    let b1 = u[i] | 0x20; u.formIndex(after: &i)
                    let b2 = u[i] | 0x20
                    isFix = (b0 == 0x66 && b1 == 0x69 && b2 == 0x78)
                } else {
                    isFix = false
                }
                return change(isFix ? .fixed : .improved, title: item.title, summary: item.description, pr: pr(item.pr))
            }
        }
    }

    /// The builds of `index` the update spans (after `from`, through `to`, by version), newest first.
    public static func spanBuilds(in index: [ReleaseNotesIndexEntry], of changelog: UpdateHighlights.Changelog) -> [String] {
        index.filter { (changelog.from.isEmpty || compare($0.shortVersion, changelog.from) > 0) && compare($0.shortVersion, changelog.to) <= 0 }
            .sorted { compare($0.shortVersion, $1.shortVersion) > 0 }
            .map(\.build)
    }

    /// Orders release versions as the page's `compareVersions` does (store.ts): the dotted numbers first, then a
    /// prerelease before its release ("2.0.0-nightly.9" < "2.0.0"), its parts numerically when both are numbers.
    static func compare(_ a: String, _ b: String) -> Int {
        if a == b { return 0 }
        let au = a.utf8
        let bu = b.utf8
        let aDash = au.firstIndex(of: 0x2D)
        let bDash = bu.firstIndex(of: 0x2D)
        let aCoreEnd = aDash ?? au.endIndex
        let bCoreEnd = bDash ?? bu.endIndex

        var ai = au.startIndex
        var bi = bu.startIndex
        var aHasMore = true
        var bHasMore = true
        let maxSteps = au.count + bu.count + 2
        var step = 0
        while (aHasMore || bHasMore) && step < maxSteps {
            step += 1
            let l: Int
            if aHasMore {
                var dot = ai
                while dot < aCoreEnd && au[dot] != 0x2E { au.formIndex(after: &dot) }
                l = Self.parseIntOrZero(a[ai..<dot])
                if dot < aCoreEnd {
                    ai = au.index(after: dot)
                } else {
                    aHasMore = false
                }
            } else {
                l = 0
            }
            let r: Int
            if bHasMore {
                var dot = bi
                while dot < bCoreEnd && bu[dot] != 0x2E { bu.formIndex(after: &dot) }
                r = Self.parseIntOrZero(b[bi..<dot])
                if dot < bCoreEnd {
                    bi = bu.index(after: dot)
                } else {
                    bHasMore = false
                }
            } else {
                r = 0
            }
            if l != r { return l < r ? -1 : 1 }
        }

        switch (aDash, bDash) {
        case (nil, nil): return 0
        case (nil, _?): return 1
        case (_?, nil): return -1
        case let (ad?, bd?):
            let apStart = au.index(after: ad)
            let bpStart = bu.index(after: bd)
            if a[apStart...] == b[bpStart...] { return 0 }
            var pi = apStart
            var qi = bpStart
            var pMore = true
            var qMore = true
            var pStep = 0
            while (pMore || qMore) && pStep < maxSteps {
                pStep += 1
                if !pMore { return -1 }
                if !qMore { return 1 }
                var pDot = pi
                while pDot < au.endIndex && au[pDot] != 0x2E { au.formIndex(after: &pDot) }
                let s = a[pi..<pDot]
                if pDot < au.endIndex { pi = au.index(after: pDot) } else { pMore = false }

                var qDot = qi
                while qDot < bu.endIndex && bu[qDot] != 0x2E { bu.formIndex(after: &qDot) }
                let t = b[qi..<qDot]
                if qDot < bu.endIndex { qi = bu.index(after: qDot) } else { qMore = false }

                if s == t { continue }
                if let n = Self.parseSmallUInt64(s), let m = Self.parseSmallUInt64(t) {
                    if n != m { return n < m ? -1 : 1 }
                    continue
                }
                if let n = Double(s), let m = Double(t) { return n < m ? -1 : 1 }
                return s < t ? -1 : 1
            }
            return 0
        }
    }

    @inline(__always)
    private static func parseIntOrZero(_ slice: Substring) -> Int {
        let utf8 = slice.utf8
        guard !utf8.isEmpty else { return 0 }
        var i = utf8.startIndex
        var negative = false
        let first = utf8[i]
        if first == 0x2D {
            negative = true
            utf8.formIndex(after: &i)
            guard i < utf8.endIndex else { return 0 }
        } else if first == 0x2B {
            utf8.formIndex(after: &i)
            guard i < utf8.endIndex else { return 0 }
        }
        var value = 0
        var digits = 0
        while i < utf8.endIndex {
            let b = utf8[i]
            guard b >= 0x30 && b <= 0x39 else { return 0 }
            digits += 1
            if digits > 18 { return Int(slice) ?? 0 }
            value = value * 10 + Int(b &- 0x30)
            utf8.formIndex(after: &i)
        }
        return negative ? -value : value
    }

    /// Fast path for unsigned integer prerelease identifiers up to 15 digits (exact in `Double` too).
    @inline(__always)
    private static func parseSmallUInt64(_ slice: Substring) -> UInt64? {
        let utf8 = slice.utf8
        guard !utf8.isEmpty && utf8.count <= 15 else { return nil }
        var value: UInt64 = 0
        for b in utf8 {
            guard b >= 0x30 && b <= 0x39 else { return nil }
            value = value &* 10 &+ UInt64(b &- 0x30)
        }
        return value
    }

    private static func category(of group: String?) -> UpdateHighlights.Category {
        switch group {
        case "fixed": .fixed
        case "improved", "changed": .improved
        case "security": .security
        default: .new
        }
    }

    private static func change(_ category: UpdateHighlights.Category, title: String, summary: String?, pr: URL?) -> Change {
        Change(group: category.rawValue, area: area(category), title: title, summary: summary, pr: pr)
    }

    private static func isGeneric(_ title: String) -> Bool {
        let trimmed = UpdatedCardWordingFastPath.trimSpaces(Substring(title))
        let utf8 = trimmed.utf8
        guard utf8.count == 22 else { return false }
        let target: StaticString = "fixes and improvements"
        return target.withUTF8Buffer { tb in
            var i = utf8.startIndex
            var k = 0
            while k < 22 {
                let b = utf8[i]
                let lowered = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b
                if lowered != tb[k] { return false }
                utf8.formIndex(after: &i)
                k += 1
            }
            return true
        }
    }
}
