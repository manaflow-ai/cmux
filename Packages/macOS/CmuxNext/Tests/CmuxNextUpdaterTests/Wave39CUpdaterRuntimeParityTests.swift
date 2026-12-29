import Foundation
import Testing
@testable import CmuxNextUpdater

@Suite("Wave39CUpdaterRuntimeParity")
nonisolated struct Wave39CUpdaterRuntimeParityTests {
    private enum Baseline {
        static let lineBreakTagRegex = try? NSRegularExpression(pattern: "<br\\s*/?>|</p>|</li>")
        static let htmlTagRegex = try? NSRegularExpression(pattern: "<[^>]+>")
        static let listMarkerCharacters = CharacterSet(charactersIn: "-•* ")
        static let nightlyVersionRegex = try? NSRegularExpression(pattern: #"^[^-]+-nightly\.\d+$"#)
        static let nightlySuffixRegex = try? NSRegularExpression(pattern: #"-nightly\.(\d+)$"#)

        static func shortVersion(_ version: String) -> String {
            let parts = version.split(separator: "-", maxSplits: 1)
            guard parts.count == 2 else { return version }
            let channel = parts[1].split(separator: ".", maxSplits: 1)
            guard channel.count == 2, channel[1].allSatisfy(\.isNumber) else { return version }
            return "\(parts[0]) \(channel[0]) \(channel[1].prefix(7))"
        }

        static func cardVersionChangelog(_ version: String) -> String {
            let short = shortVersion(version)
            let words = short.split(separator: " ", maxSplits: 1)
            guard words.count == 2, words[1].hasPrefix("nightly ") else { return short }
            return String(words[1])
        }

        static func cardVersionText(_ version: String) -> String {
            guard let match = nightlySuffixRegex?.firstMatch(in: version, range: NSRange(version.startIndex..., in: version)),
                  let range = Range(match.range, in: version) else { return version }
            let suffix = version[range].dropFirst("-nightly.".count)
            return "nightly \(suffix.prefix(7))"
        }

        static func isNightly(_ version: String) -> Bool {
            nightlyVersionRegex?.firstMatch(in: version, range: NSRange(version.startIndex..., in: version)) != nil
        }

        static func lines(_ description: String?) -> [String] {
            guard let description else { return [] }
            let withNewlines = lineBreakTagRegex?.stringByReplacingMatches(
                in: description, range: NSRange(description.startIndex..., in: description), withTemplate: "\n") ?? description
            let plain = htmlTagRegex?.stringByReplacingMatches(
                in: withNewlines, range: NSRange(withNewlines.startIndex..., in: withNewlines), withTemplate: "") ?? withNewlines
            return plain.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: listMarkerCharacters) }
                .filter { !$0.isEmpty }
        }

        static func compare(_ a: String, _ b: String) -> Int {
            func split(_ v: String) -> (core: [Int], pre: String?) {
                let dash = v.firstIndex(of: "-")
                let core = v[..<(dash ?? v.endIndex)].split(separator: ".", omittingEmptySubsequences: false).map { Int($0) ?? 0 }
                return (core, dash.map { String(v[v.index(after: $0)...]) })
            }
            let x = split(a), y = split(b)
            for i in 0..<max(x.core.count, y.core.count) {
                let l = i < x.core.count ? x.core[i] : 0, r = i < y.core.count ? y.core[i] : 0
                if l != r { return l < r ? -1 : 1 }
            }
            guard x.pre != y.pre else { return 0 }
            guard let xp = x.pre else { return 1 }
            guard let yp = y.pre else { return -1 }
            let px = xp.split(separator: ".", omittingEmptySubsequences: false), py = yp.split(separator: ".", omittingEmptySubsequences: false)
            for i in 0..<max(px.count, py.count) {
                guard i < px.count else { return -1 }
                guard i < py.count else { return 1 }
                let (s, t) = (px[i], py[i])
                if s == t { continue }
                if let n = Double(s), let m = Double(t) { return n < m ? -1 : 1 }
                return s < t ? -1 : 1
            }
            return 0
        }

        static func dayFormatter() -> DateFormatter {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = TimeZone(identifier: "UTC")
            f.dateFormat = "yyyy-MM-dd"
            return f
        }
    }

    @Test func changelogAndVersionParity() {
        let versions = [
            "1.0.0-nightly.3845050428001",
            "1.0.0-nightly.123",
            "1.0.0-beta.3",
            "1.0.1",
            "2.0.0-nightly.9",
            "2.0.0-nightly.10",
            "2.0.0-rc.1",
            "2.0.0",
            "1.0.0--nightly.12345678",
            "-nightly.12345678",
            "1.0.0-nightly.",
            "1.0.0-nightly.abc",
            "1.0-alpha.1.2",
            "1.0.0.0-nightly.1",
            "1.0.0-a.1.b",
            "1.0.0-a.1",
            "",
        ]
        for v in versions {
            #expect(UpdateChangelog.shortVersion(v) == Baseline.shortVersion(v))
            #expect(UpdateChangelog.cardVersion(v) == Baseline.cardVersionChangelog(v))
            #expect(UpdatedCardText.cardVersion(v) == Baseline.cardVersionText(v))
            #expect(UpdatedCardText.isNightlyVersion(v) == Baseline.isNightly(v))
        }
        for a in versions {
            for b in versions {
                #expect(UpdatedCardText.compare(a, b) == Baseline.compare(a, b), "compare(\(a), \(b))")
            }
        }

        let descriptions: [String?] = [
            nil,
            "",
            "Plain line\n- Bullet one\n• Bullet two\n* Bullet three",
            "<ul><li>New: Fast tabs</li><li>Fixed: Memory leak</li></ul>",
            "<p>First</p><p>Second<br>Third<br />Fourth<br/>Fifth</p>",
            "<b>Bold</b> and <> empty and <foo <br>> nested",
            "\t - \tKeep inner tab\t - \t",
            "\u{00A0}NBSP\u{00A0}\n• Café\n- 日本語",
        ]
        for desc in descriptions {
            #expect(UpdateChangelog.lines(desc) == Baseline.lines(desc))
        }
    }

    @Test func utcDateDayAndInstantParity() {
        let df = Baseline.dayFormatter()
        let dateStrings = [
            "2026-10-10", "2024-02-29", "2023-02-29", "2000-02-29", "1900-02-29",
            "1970-01-01", "1969-12-31", "2026-13-01", "2026-00-10", "2026-04-31",
            "2026-1-5", "invalid", "", "1600-01-01", "2099-12-31",
        ]
        for s in dateStrings {
            #expect(UpdateChangelog.day(s) == df.date(from: s), "UpdateChangelog.day(\(s))")
        }

        let timestamps: [Double] = [
            0, 0.1, 0.9, -0.1, -0.9, -1.0, -86400.0, -86400.5,
            1_791_590_400.0, 1_791_590_401.0, 1_791_676_799.9, 1_791_676_800.0,
            951_782_400.0, 1_709_164_800.0, 1_709_251_199.0, 2_524_608_000.0,
        ]
        for ts in timestamps {
            let d = Date(timeIntervalSince1970: ts)
            #expect(UpdateHighlights.day(d) == df.string(from: d), "day(\(ts))")
            let iso = d.formatted(.iso8601)
            let expectedInstant = iso.hasSuffix("T00:00:00Z") ? nil : iso
            #expect(UpdateHighlights.instant(d) == expectedInstant, "instant(\(ts))")
        }
    }

    @Test func wordingFastPathDifferentialParity() {
        let samples = [
            "",
            "   ",
            "Add sidebar workspace groups.",
            "  Fixed login crash...  ",
            "\"Quoted title!…\"",
            "“Curly quoted”",
            "«French»",
            "macOS window shadow",
            "iOS sync status",
            "macOSx not brand",
            "Summary...",
            "Sentence ends here。",
            "Question？",
            "Exclamation!",
            "summary-12",
            "appcast-0",
            "manual-12",
            "Fix crash (#12345)  ",
            "The quick brown fox",
            "the quick brown fox",
            "a tab opens",
            "an icon shows",
            "another item",
            "Merge branch main",
            "Revert \"Add feature\" (#9001)",
            "Revert \"Simple\"",
            "Revert \"\"",
            "bead: cx-123",
            "en", "en-US", "EN_GB", "english", "fr-FR",
            "Fix  multiple   spaces , before . stops !",
            "(wrapped detail)",
            "(multi\nline)",
            "— leading and trailing —",
            "Caf\u{0065}\u{0301} ‘single’ ’quote’",
            "add new sidebar",
            "fix2 not word",
            "page", "tab", "tabs", "entry", "day", "city", "key",
        ]
        for s in samples {
            #expect(UpdatedCardWordingFastPath.stripTrailingDots(s) == P.trailingDots.replacingAll(in: s))
            #expect(UpdatedCardWordingFastPath.stripEndStops(s) == P.endStops.replacingAll(in: s))
            #expect(UpdatedCardWordingFastPath.stripOuterQuotes(s) == P.outerQuotes.replacingAll(in: s))
            #expect(UpdatedCardWordingFastPath.stripEdgeDots(s) == P.edgeDots.replacingAll(in: s))
            #expect(UpdatedCardWordingFastPath.stripEdgePunct(s) == P.edgePunct.replacingAll(in: s))
            #expect(UpdatedCardWordingFastPath.stripTrailingJoinPunct(s) == P.trailingJoinPunct.replacingAll(in: s))
            #expect(UpdatedCardWordingFastPath.stripLeadingJoinPunct(s) == P.leadingJoinPunct.replacingAll(in: s))
            #expect(UpdatedCardWordingFastPath.unwrapWholeParen(s) == P.wholeParen.replacingAll(in: s, with: "$1"))
            #expect(UpdatedCardWordingFastPath.collapseWhitespace(s) == P.whitespaceRun.replacingAll(in: s, with: " "))
            #expect(UpdatedCardWordingFastPath.whitespaceSplitCount(s) == P.whitespaceRun.split(s).count)
            #expect(UpdatedCardWordingFastPath.stripSpaceBeforeStop(s) == P.spaceBeforeStop.replacingAll(in: s, with: "$1"))
            #expect(UpdatedCardWordingFastPath.isPlainWordStart(s) == P.plainWordStart.test(s))
            #expect(UpdatedCardWordingFastPath.isLeadingBrand(s) == P.leadingBrand.test(s))
            #expect(UpdatedCardWordingFastPath.isSentenceEnd(s) == P.sentenceEnd.test(s))
            #expect(UpdatedCardWordingFastPath.isMachineID(s) == P.machineID.test(s))
            #expect(UpdatedCardWordingFastPath.bareSubject(s) == P.prSuffix.replacingAll(in: s).trimmingCharacters(in: .whitespacesAndNewlines))
            #expect(UpdatedCardWordingFastPath.stripLeadingArticle(s) == P.leadingArticle.replacingFirst(in: s))
            #expect(UpdatedCardWordingFastPath.isMergeRevertBead(s) == P.mergeRevertBead.test(s))
            #expect(UpdatedCardWordingFastPath.isEnglishCode(s) == P.englishCode.test(s))
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            #expect(UpdatedCardWordingFastPath.extractRevert(trimmed) == P.revert.first(trimmed).flatMap { P.revert.group($0, 1, in: trimmed) })
            #expect(UpdatedCardWordingFastPath.leadingWord(s).map(String.init) == P.leadingWord.first(s).flatMap { P.leadingWord.group($0, 1, in: s) })
            let refTitleKey = P.endStops.replacingAll(in: P.whitespaceRun.replacingAll(in: P.curlySingle.replacingAll(in: s.precomposedStringWithCompatibilityMapping, with: "'"), with: " ").trimmingCharacters(in: .whitespacesAndNewlines)).lowercased()
            #expect(UpdatedCardWordingFastPath.titleKey(s) == refTitleKey)
        }
    }
}
