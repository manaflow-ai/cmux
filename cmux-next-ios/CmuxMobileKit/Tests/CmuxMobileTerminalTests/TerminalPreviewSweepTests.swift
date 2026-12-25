import Testing
@testable import CmuxMobileTerminal

/// A terminal not opened in this launch gets a frame of its page drawn by the phone, one at a
/// time, without opening it and without loading the Mac: these are the order and the stops.
@Suite struct TerminalPreviewSweepTests {
    typealias Sweep = TerminalPreviewSweep<String>
    static let rests = Sweep.Conditions(gridShown: true)
    /// An open tab ahead of every tab listed: the first listed is the nearest.
    static let before = -1

    static func tab(_ id: String, capturable: Bool = true, started: Bool = false, built: Bool = false, frameAge: Double? = nil,
                    outputSince: Bool = false) -> Sweep.Tab {
        .init(id: id, capturable: capturable, started: started, built: built, frameAge: frameAge, outputSince: outputSince)
    }

    @Test func onlyWhileTheGridShowsAndRests() {
        #expect(Self.rests.mayRun)
        #expect(!Sweep.Conditions().mayRun, "a page shows")
        #expect(!Sweep.Conditions(gridShown: true, scrolling: true).mayRun)
        #expect(!Sweep.Conditions(gridShown: true, zooming: true).mayRun, "the person opened a tab")
        #expect(!Sweep.Conditions(gridShown: true, sceneActive: false).mayRun)
        #expect(!Sweep.Conditions(gridShown: true, lowPower: true).mayRun)
        #expect(!Sweep.Conditions(gridShown: true, hot: true).mayRun)
        var sweep = Sweep()
        let stopped = sweep.next([Self.tab("a")], active: 9, conditions: .init(gridShown: true, scrolling: true), now: 0)
        #expect(stopped == nil)
    }

    @Test func oneCaptureAtATime() {
        var sweep = Sweep()
        let tabs = (0..<10).map { Self.tab("t\($0)") }
        var drawn: [String] = []
        var now = 0.0
        while let id = sweep.next(tabs.filter { !drawn.contains($0.id) }, active: 99, conditions: Self.rests, now: now) {
            #expect(sweep.inFlight == id)
            let second = sweep.next(tabs, active: 99, conditions: Self.rests, now: now)
            #expect(second == nil, "never two")
            drawn.append(id)
            sweep.finished(id, drew: true, now: now)
            now += 1
        }
        #expect(drawn.count == 10)
        #expect(sweep.inFlight == nil)
    }

    /// The cards the grid built go first, then the others; each nearest the open tab first.
    @Test func builtCardsFirstThenNearestTheOpenTab() {
        let tabs = [
            Self.tab("t0"), Self.tab("t1", built: true), Self.tab("t2"), Self.tab("t3", started: true),
            Self.tab("t4", built: true), Self.tab("t5", built: true), Self.tab("t6"), Self.tab("t7"),
        ]
        #expect(Sweep.order(tabs, active: 3) == ["t4", "t1", "t5", "t2", "t0", "t6", "t7"])
    }

    /// Attaching would start a parked tab's shell; an ended one has nothing; an opened one draws
    /// its own frames; an agent chat or a browser is no terminal.
    @Test func neverAParkedEndedOrOpenedTab() {
        #expect(!Self.tab("parked", capturable: false).wantsFrame)
        #expect(!Self.tab("opened", started: true).wantsFrame)
        var sweep = Sweep()
        let tabs = [Self.tab("parked", capturable: false), Self.tab("opened", started: true)]
        let none = sweep.next(tabs, active: 9, conditions: Self.rests, now: 0)
        #expect(none == nil)
    }

    @Test func aFreshFrameIsLeftAloneUnlessTheMacDrewSince() {
        #expect(Self.tab("none").wantsFrame)
        #expect(!Self.tab("fresh", frameAge: 60).wantsFrame)
        #expect(Self.tab("old", frameAge: Sweep.fresh).wantsFrame)
        #expect(Self.tab("drew", frameAge: 60, outputSince: true).wantsFrame)
        #expect(!Self.tab("drawing", frameAge: 3, outputSince: true).wantsFrame, "at most every redraw")
    }

    /// Opening a tab gives the capture up; it is tried again when the grid rests again.
    @Test func openingATabCancelsAtOnce() {
        var sweep = Sweep()
        let tabs = [Self.tab("a"), Self.tab("b")]
        let first = sweep.next(tabs, active: Self.before, conditions: Self.rests, now: 0)
        #expect(first == "a")
        let cancelled = sweep.cancel()
        #expect(cancelled == "a")
        #expect(sweep.inFlight == nil)
        let whileZooming = sweep.next(tabs, active: Self.before, conditions: .init(gridShown: true, zooming: true), now: 1)
        #expect(whileZooming == nil)
        let again = sweep.next(tabs, active: Self.before, conditions: Self.rests, now: 2)
        #expect(again == "a")
    }

    @Test func aCaptureThatBroughtNothingWaits() {
        var sweep = Sweep()
        let tabs = [Self.tab("a"), Self.tab("b")]
        let first = sweep.next(tabs, active: Self.before, conditions: Self.rests, now: 0)
        #expect(first == "a")
        sweep.finished("a", drew: false, now: 2)
        let second = sweep.next(tabs, active: Self.before, conditions: Self.rests, now: 3)
        #expect(second == "b")
        sweep.finished("b", drew: true, now: 4)
        let soon = sweep.next([tabs[0]], active: Self.before, conditions: Self.rests, now: 10)
        #expect(soon == nil)
        let later = sweep.next([tabs[0]], active: Self.before, conditions: Self.rests, now: 2 + Sweep.retry)
        #expect(later == "a")
    }

    @Test func aMemoryWarningHoldsTheSweep() {
        var sweep = Sweep()
        let tabs = [Self.tab("a")]
        sweep.memoryWarning(now: 100)
        let held = sweep.next(tabs, active: 9, conditions: Self.rests, now: 100 + Sweep.memoryHold - 1)
        #expect(held == nil)
        #expect(sweep.heldFor(now: 130) == Sweep.memoryHold - 30)
        let after = sweep.next(tabs, active: 9, conditions: Self.rests, now: 100 + Sweep.memoryHold)
        #expect(after == "a")
    }
}
