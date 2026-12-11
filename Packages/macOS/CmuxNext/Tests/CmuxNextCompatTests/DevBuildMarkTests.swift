import Foundation
import Testing
@testable import CmuxNextCompat

/// The DEV build's mark in its window chrome names the build that runs (commit, slot, build time, branch or PR), so
/// a rollback or a clone is told apart at a glance; every other kind of build shows none.
@Suite struct DevBuildMarkTests {
    let utc = TimeZone(identifier: "UTC")!
    var calendar: Calendar { var c = Calendar(identifier: .gregorian); c.timeZone = utc; return c }
    let locale = Locale(identifier: "en_US_POSIX")

    func mark(_ bundleID: String?, tag: String? = nil, _ info: [String: Any]) -> DevBuildMark? {
        DevBuildMark(info: info, identity: BuildIdentity(bundleID: bundleID, bundledTag: tag))
    }

    @Test func onlyDevBuildsHaveOne() {
        let info: [String: Any] = ["CMUXCommit": "1a2b3c4d5e6f"]
        #expect(mark("com.cmuxterm.app.nightly", info) == nil)
        #expect(mark("com.cmuxterm.app", info) == nil)
        #expect(mark("com.cmuxterm.app.rc", info) == nil)
        #expect(mark("com.cmuxterm.app.staging.qa", tag: "qa", info) == nil)
        #expect(mark(nil, info) == nil)
        #expect(mark("com.apple.dt.xctest.tool", info) == nil)
        #expect(mark("com.cmuxterm.app.debug.next", tag: "next", info) != nil)
        // A side copy of a warm slot's DEV build (side-instance.sh) is DEV too.
        #expect(mark("com.cmuxterm.app.debug.warm.a.side-warm-a-b4671f", tag: "warm-a", info)?.slot == "warm-a")
    }

    @Test func theLineNamesCommitSlotTimeAndBranchInThatOrder() throws {
        let built = try #require(ISO8601DateFormatter().date(from: "2026-12-11T05:40:00Z"))
        let m = try #require(mark("com.cmuxterm.app.debug.warm-a", tag: "warm-a",
                                  ["CMUXCommit": "1a2b3c4d5e6f", "CMUXCommitDirty": true,
                                   "CMUXBranch": "lane/dev-build-rollback", "CMUXBuildTime": "2026-12-11T05:40:00Z"]))
        #expect(m.built == built)
        let sameDay = m.line(now: built.addingTimeInterval(600), calendar: calendar, locale: locale)
        #expect(sameDay.hasPrefix("DEV 1a2b3c4* \u{00B7} warm-a \u{00B7} "))
        #expect(sameDay.hasSuffix(" \u{00B7} lane/dev-build-rollback"))
        #expect(!sameDay.contains("Dec"))
        let nextDay = m.line(now: built.addingTimeInterval(2 * 86_400), calendar: calendar, locale: locale)
        #expect(nextDay.contains("Dec"))
        #expect(m.details.contains("1a2b3c4d5e6f"))
        #expect(m.details.contains("with local edits"))
    }

    @Test func aBuildWithNothingStampedStillSaysDev() throws {
        let m = try #require(mark("com.cmuxterm.app.debug", [:]))
        #expect(m.line() == "DEV (no commit)")
    }

    @Test func pullRequestRefsReadAsPRs() {
        #expect(DevBuildMark.branchLabel("refs/pull/80046/head") == "PR #80046")
        #expect(DevBuildMark.branchLabel("pull/12/head") == "PR #12")
        #expect(DevBuildMark.branchLabel("pr/7") == "PR #7")
        #expect(DevBuildMark.branchLabel("refs/heads/lane/x") == "lane/x")
        #expect(DevBuildMark.branchLabel("origin/feat-cmux-next") == "feat-cmux-next")
        #expect(DevBuildMark.branchLabel("HEAD") == nil)
        #expect(DevBuildMark.branchLabel("") == nil)
    }
}
