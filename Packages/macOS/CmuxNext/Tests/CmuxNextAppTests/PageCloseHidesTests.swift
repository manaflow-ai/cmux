import CmuxNextTabs
import Foundation
import Testing

/// `PageCloseHides` (Leo 2026-12-04, "waiting for a tab to load then closing instead of just closing it"): a tab whose
/// page decides its close is out of its strip at once; its page's close lifts the hide, its question restores it, and a
/// page silent past the limit closes it without asking. Each hide ends once.
@MainActor @Suite struct PageCloseHidesTests {
    final class Recorder {
        var events: [String] = []
        func hide(_ id: String, joins: Bool = false) -> PageCloseHides.Hide {
            .init(lift: { self.events.append("lift \(id)") }, restore: { self.events.append("restore \(id)") },
                  joinClose: { if joins { self.events.append("join \(id)") }; return joins },
                  close: { self.events.append("close \(id)") })
        }
    }

    @Test func aPagesCloseLiftsItsHideOnce() {
        let recorder = Recorder(), hides = PageCloseHides()
        hides.hide(["a"]) { recorder.hide($0) }
        #expect(hides.contains("a"))
        #expect(!hides.pageClosed("a"))
        hides.lift(["a"]) // the close's own prepare: already lifted
        #expect(!hides.restore("a"))
        #expect(recorder.events == ["lift a"])
        #expect(!hides.contains("a"))
    }

    @Test func aGroupedPagesCloseKeepsItsHideUntilTheGroupCloses() {
        let recorder = Recorder(), hides = PageCloseHides()
        hides.hide(["a"]) { recorder.hide($0, joins: true) }
        #expect(hides.pageClosed("a"))
        #expect(hides.pageClosed("a"))
        #expect(!hides.restore("a"))
        #expect(hides.contains("a"))
        #expect(recorder.events == ["join a"])
        hides.lift(["a"])
        #expect(recorder.events == ["join a", "lift a"])
        #expect(!hides.contains("a"))
    }

    @Test func aPageThatAsksBringsItsTabBack() {
        let recorder = Recorder(), hides = PageCloseHides()
        hides.hide(["a", "b"]) { recorder.hide($0) }
        #expect(hides.restore("b"))
        #expect(recorder.events == ["restore b"])
        #expect(hides.contains("a") && !hides.contains("b"))
    }

    @Test func aFinalTabAlsoHidesWhileItsPageDecides() {
        let recorder = Recorder(), hides = PageCloseHides()
        hides.hide(["a"]) { recorder.hide($0) }
        #expect(hides.contains("a") && recorder.events.isEmpty)
    }

    @Test func aSilentPageClosesPastTheLimit() async throws {
        let recorder = Recorder(), hides = PageCloseHides()
        hides.limit = .milliseconds(50)
        hides.hide(["a"]) { recorder.hide($0) }
        let until = ContinuousClock.now + .seconds(5)
        while recorder.events.isEmpty, ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        #expect(recorder.events == ["close a"])
        #expect(!hides.contains("a"))
        #expect(!hides.restore("a"))
        #expect(!hides.pageClosed("a"))
        #expect(recorder.events == ["close a"], "late page events must not end an expired hide again")
    }
}
