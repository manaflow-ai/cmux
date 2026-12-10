import CmuxNextTabs
import Foundation
import Testing

/// `PageCloseHides` (Leo 2026-12-04, "waiting for a tab to load then closing instead of just closing it"): a tab whose
/// page decides its close is out of its strip at once; its page's close lifts the hide, its question restores it, and a
/// page silent past the limit closes it without asking. Each hide ends once.
@MainActor @Suite struct PageCloseHidesTests {
    final class Recorder {
        var events: [String] = []
        func hide(_ id: String) -> PageCloseHides.Hide {
            .init(lift: { self.events.append("lift \(id)") }, restore: { self.events.append("restore \(id)") },
                  close: { self.events.append("close \(id)") })
        }
    }

    @Test func aPagesCloseLiftsItsHideOnce() {
        let recorder = Recorder(), hides = PageCloseHides()
        hides.hide(["a"], by: recorder.hide)
        #expect(hides.contains("a"))
        hides.pageRequested("a", close: true)
        hides.lift(["a"]) // the close's own prepare: already lifted
        hides.pageRequested("a", close: false)
        #expect(recorder.events == ["lift a"])
        #expect(!hides.contains("a"))
    }

    @Test func aPageThatAsksBringsItsTabBack() {
        let recorder = Recorder(), hides = PageCloseHides()
        hides.hide(["a", "b"], by: recorder.hide)
        hides.pageRequested("b", close: false)
        #expect(recorder.events == ["restore b"])
        #expect(hides.contains("a") && !hides.contains("b"))
    }

    @Test func aFinalTabAlsoHidesWhileItsPageDecides() {
        let recorder = Recorder(), hides = PageCloseHides()
        hides.hide(["a"], by: recorder.hide)
        #expect(hides.contains("a") && recorder.events.isEmpty)
    }

    @Test func aSilentPageClosesPastTheLimit() async throws {
        let recorder = Recorder(), hides = PageCloseHides()
        hides.limit = .milliseconds(50)
        hides.hide(["a"], by: recorder.hide)
        let until = ContinuousClock.now + .seconds(5)
        while recorder.events.isEmpty, ContinuousClock.now < until { try await Task.sleep(for: .milliseconds(10)) }
        #expect(recorder.events == ["close a"])
        #expect(!hides.contains("a"))
        hides.pageRequested("a", close: false)
        hides.pageRequested("a", close: true)
        #expect(recorder.events == ["close a"], "late page events must not end an expired hide again")
    }
}
