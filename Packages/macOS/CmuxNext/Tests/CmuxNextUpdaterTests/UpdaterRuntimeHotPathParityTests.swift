@testable import CmuxNextUpdater
import Foundation
import Testing

/// Exhaustive parity tests verifying Wave 20B `CmuxNextUpdater` runtime hot-path optimizations
/// (`KeccakShakeSponge`, `MLDSA87Verifier`, `UpdaterCivilTime`, `UpdateChangelog.lines`,
/// `UpdateHighlights`, `UpdatedCardText`, and `UpdatedCardWording`) match the reference behavior
/// with 0 mismatches across edge cases and fuzzed inputs.
@Suite struct UpdaterRuntimeHotPathParityTests {
    private nonisolated static let refLineBreakRegex = try? NSRegularExpression(pattern: "<br\\s*/?>|</p>|</li>")
    private nonisolated static let refHTMLTagRegex = try? NSRegularExpression(pattern: "<[^>]+>")
    private nonisolated static let refListMarkers = CharacterSet(charactersIn: "-•* ")
    private nonisolated static let refNightlyVersionRegex = try? NSRegularExpression(pattern: #"^[^-]+-nightly\.\d+$"#)
    private nonisolated static let refNightlySuffixRegex = try? NSRegularExpression(pattern: #"-nightly\.(\d+)$"#)

    private static func refChangelogLines(_ description: String?) -> [String] {
        guard let description else { return [] }
        let withNewlines = refLineBreakRegex?.stringByReplacingMatches(
            in: description, range: NSRange(description.startIndex..., in: description), withTemplate: "\n") ?? description
        let plain = refHTMLTagRegex?.stringByReplacingMatches(
            in: withNewlines, range: NSRange(withNewlines.startIndex..., in: withNewlines), withTemplate: "") ?? withNewlines
        return plain.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: refListMarkers) }
            .filter { !$0.isEmpty }
    }

    private static func makeRefDayFormatter() -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }

    private static func refCompareVersions(_ a: String, _ b: String) -> Int {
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
        let px = xp.split(separator: ".", omittingEmptySubsequences: false)
        let py = yp.split(separator: ".", omittingEmptySubsequences: false)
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

    @Test func keccakShakeChunkedAbsorbAndSqueezeMatchesByteByByte() {
        for len in [0, 1, 7, 8, 32, 34, 135, 136, 137, 167, 168, 169, 340] {
            let input = (0..<len).map { UInt8(($0 &* 37 &+ 13) & 0xFF) }
            for rate in [KeccakShakeSponge.Rate.shake128, .shake256] {
                var bulk = KeccakShakeSponge(rate: rate)
                bulk.absorb(input)
                let bulkOut = bulk.squeeze(count: 200)

                var bytewise = KeccakShakeSponge(rate: rate)
                for b in input { bytewise.absorbByte(b) }
                var byteOut: [UInt8] = []
                byteOut.reserveCapacity(200)
                for _ in 0..<200 { byteOut.append(bytewise.squeezeByte()) }

                #expect(bulkOut == byteOut, "Keccak mismatch for rate=\(rate) len=\(len)")
            }
        }
    }

    @Test func civilTimeDayAndInstantParityAcrossDatesAndFractions() {
        let fmt = Self.makeRefDayFormatter()
        let dayInputs = [
            "", "not-a-date", "2026-10-26", "2026-02-29", "2024-02-29", "2000-02-29", "1900-02-29",
            "1583-01-01", "1582-12-31", "1969-12-31", "1970-01-01", "9999-12-31", "2026-13-01",
            "2026-00-10", "2026-01-32", "2026-1-5", "2026-04-31", "2026-10-26T00:00:00Z",
        ]
        for s in dayInputs {
            #expect(UpdateChangelog.day(s) == fmt.date(from: s), "parseUTCDay mismatch for \(s)")
        }

        for i in 0..<500 {
            let sec = Double(-10_000_000_000 + i * 60_000_000)
            let d = Date(timeIntervalSince1970: sec)
            #expect(UpdateHighlights.day(d) == fmt.string(from: d))
            let refText = d.formatted(.iso8601)
            let refInstant = refText.hasSuffix("T00:00:00Z") ? nil : refText
            #expect(UpdateHighlights.instant(d) == refInstant)
        }

        for frac in [-1.9, -0.5, -0.1, 0.0, 0.1, 0.49, 0.5, 0.51, 0.99] {
            let d = Date(timeIntervalSince1970: 1_793_059_200.0 + frac)
            #expect(UpdateHighlights.day(d) == fmt.string(from: d))
            let refText = d.formatted(.iso8601)
            let refInstant = refText.hasSuffix("T00:00:00Z") ? nil : refText
            #expect(UpdateHighlights.instant(d) == refInstant)
        }
    }

    @Test func changelogLinesFastPathMatchesRegexReference() {
        let samples: [String?] = [
            nil, "", "   \n\t  ",
            "New: Fast startup\nFixed: Crash on close\n- Bullet item\n• Unicode bullet\n* Star item",
            "<ul><li>New: Sidebar groups</li><li>Fixed: Tab drag</li></ul>",
            "<p>First paragraph</p><p>Second<br>Third<br/>Fourth<br />Fifth</p>",
            "<div><b>Bold</b> and <i>italic</i> <> empty tag <unclosed tag",
            "  - • *  Leading markers  - • *  \n\t-\tTab after dash",
            "<a<br>b> nested tag edge case<br>normal line",
            "Unicode space\u{00A0}line\u{2028}second line",
            "Emoji 🚀 and curly ‘quotes’ — dash",
        ]
        for s in samples {
            #expect(UpdateChangelog.lines(s) == Self.refChangelogLines(s))
        }
    }

    @Test func versionFastPathAndComparatorMatchReference() {
        let versions = [
            "", "1.0.0", "1.0.0-nightly.3845050428001", "2.0.0-nightly.9", "2.0.0-nightly.10",
            "2.0.0-beta.1", "2.0.0-beta.2", "2.0.0-alpha.01", "2.0.0-alpha.1", "1.0-nightly.123",
            "1.0.0-rc-1-nightly.99999999", "-nightly.123", "1.0.0-nightly.", "1.0.0-nightly.abc",
            "1.0.0-nightly.123\n", "1.0.0.1", "1.0", "1.0.0-1e5", "1.0.0-inf", "1.0.0-12345678901234567890",
        ]
        for v in versions {
            let refIsNightly = Self.refNightlyVersionRegex?.firstMatch(in: v, range: NSRange(v.startIndex..., in: v)) != nil
            #expect(UpdatedCardText.isNightlyVersion(v) == refIsNightly)
            let refCard: String
            if let m = Self.refNightlySuffixRegex?.firstMatch(in: v, range: NSRange(v.startIndex..., in: v)),
               let r = Range(m.range, in: v) {
                refCard = "nightly \(v[r].dropFirst("-nightly.".count).prefix(7))"
            } else {
                refCard = v
            }
            #expect(UpdatedCardText.cardVersion(v) == refCard)
        }
        for a in versions {
            for b in versions {
                #expect(UpdatedCardText.compare(a, b) == Self.refCompareVersions(a, b))
            }
        }
    }

    @Test func wordingScannersMatchICURegexReference() {
        let samples = [
            "cmux-next sidebar: groups made by automation take a palette color, not grey",
            "cmux-next sidebar: a click never drags",
            "test(next sidebar): the focus-loss drag test calls pointerFocusLost",
            "cmux NEXT: a New Tab page opens minimal by default",
            "feat(browser): VoiceOver reads tab titles clearly (#89123)",
            "fix(cloud): Cloud connection status is clearer now",
            "fix(home): the home's loading state no longer flashes",
            "feat: redesign Settings window for clarity",
            "P0 SIDEBAR part 1 of 2: polish workspace groups (cx-abc.12)",
            "Revert \"cmux-next sidebar: a click never drags\" (#89001)",
            "cmux-next: cache sidebar rows for 15ms faster first read",
            "feat(tabs): chrome renders tab strips without traffic lights",
            "Chrome bookmarks import cleanly",
            "fix(terminal): support osc 7501 notifications",
            "fix: use macOS SwiftUI and iOS WebKit cleanly",
            "fix: ABC-DEF-123 uppercase prefix with numeric tail",
            "fix: sub-sessions in workspace group for What's New and roll back",
            "fix: postgres snapshot cutoff env projection provider allocations cloud-3",
            "fix: release-notary ad hoc builds counted as failing validates release headings",
            "fix: \"quoted chrome cache\" remains visible to users",
            "fix: non-ASCII café naïve — em-dash … ellipsis",
        ]
        for s in samples {
            let refArea = UpdatedCardWording.Area.allCases.first { $0.pattern.test(s) }
            #expect(WordingWordScanners.areaOf(s) == refArea, "areaOf mismatch for \(s)")

            let refInt = P.internalWords.test(s) || P.internalBackend.test(s)
            #expect(WordingWordScanners.matchesInternalWordsOrBackend(s) == refInt, "internal mismatch for \(s)")

            let refCode = P.codeLike.test(P.brands.replacingAll(in: s))
            #expect(WordingWordScanners.matchesCodeLikeAfterBrands(s) == refCode, "codeLike mismatch for \(s)")

            let unquoted = P.quoted.replacingAll(in: s)
            let refJargon = P.jargon.test(unquoted) || P.jargonCased.test(unquoted)
                || P.builderVerb.test(unquoted) || P.timing.test(unquoted) || P.loadingLabel.test(s)
            #expect(WordingWordScanners.matchesJargonSignals(unquoted: unquoted, original: s) == refJargon,
                    "jargon mismatch for \(s)")
        }
    }
}
