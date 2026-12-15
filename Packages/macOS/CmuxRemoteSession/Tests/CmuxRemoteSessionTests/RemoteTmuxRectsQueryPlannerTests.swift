import Testing
@testable import CmuxRemoteSession

@Suite struct RemoteTmuxRectsQueryPlannerTests {
    private func key(_ layout: String, zoomed: Bool = false) -> RemoteTmuxRawLayoutKey {
        RemoteTmuxRawLayoutKey(layout: layout, visibleLayout: layout, zoomed: zoomed)
    }

    /// Stages a fresh layout for each window, with no queries of their own out.
    private func stageAll(
        _ windows: ClosedRange<Int>, in planner: inout RemoteTmuxRectsQueryPlanner
    ) {
        for id in windows {
            let owes = planner.stage(windowId: id, layout: key("L\(id)"), windowQueryInFlight: false)
            #expect(owes)
        }
    }

    /// Plans the owed queries as if every owed window still awaits one.
    private func plan(
        _ planner: inout RemoteTmuxRectsQueryPlanner, afterStreamRead: Bool = true
    ) -> RemoteTmuxRectsQueryRequest? {
        planner.planOwedQueries(afterStreamRead: afterStreamRead) { _ in true }
    }

    @Test func anAnnouncementThatRepeatsTheStagedLayoutIsSkipped() {
        var planner = RemoteTmuxRectsQueryPlanner()
        _ = planner.stage(windowId: 4, layout: key("a"), windowQueryInFlight: false)
        #expect(planner.isRepeat(key("a"), windowId: 4, hasTree: true))
        #expect(!planner.isRepeat(key("b"), windowId: 4, hasTree: true))
        #expect(!planner.isRepeat(key("a", zoomed: true), windowId: 4, hasTree: true))
        #expect(!planner.isRepeat(key("a"), windowId: 5, hasTree: true))
        // Without a tree there is nothing the repeat could stand for.
        #expect(!planner.isRepeat(key("a"), windowId: 4, hasTree: false))
    }

    @Test func aLayoutStagedWithoutRawStringsIsNeverARepeat() {
        var planner = RemoteTmuxRectsQueryPlanner()
        _ = planner.stage(windowId: 4, layout: key("a"), windowQueryInFlight: false)
        _ = planner.stage(windowId: 4, layout: nil, windowQueryInFlight: false)
        #expect(planner.stagedLayout(windowId: 4) == nil)
        #expect(!planner.isRepeat(key("a"), windowId: 4, hasTree: true))
    }

    @Test func aLayoutStagedWhileItsWindowQueryIsOutIsCoveredByThatReply() {
        var planner = RemoteTmuxRectsQueryPlanner()
        let owes = planner.stage(windowId: 2, layout: key("b"), windowQueryInFlight: true)
        #expect(!owes)
        #expect(planner.owedWindows.isEmpty)
        // The new layout is still the one a later repeat compares against.
        #expect(planner.isRepeat(key("b"), windowId: 2, hasTree: true))
        #expect(plan(&planner) == nil)
    }

    @Test func eightOrMoreOwedWindowsShareOneSessionQuery() {
        var planner = RemoteTmuxRectsQueryPlanner()
        stageAll(1...8, in: &planner)
        #expect(plan(&planner) == .session(Array(1...8)))
        #expect(planner.owedWindows.isEmpty)
    }

    @Test func fewerThanEightOwedWindowsGetOneQueryEach() {
        var planner = RemoteTmuxRectsQueryPlanner()
        for id in [7, 3, 5, 1, 6, 2, 4] {
            _ = planner.stage(windowId: id, layout: key("L\(id)"), windowQueryInFlight: false)
        }
        #expect(plan(&planner) == .windows(Array(1...7)))
        #expect(planner.owedWindows.isEmpty)
    }

    @Test func theThresholdCountsOnlyWindowsStillAwaitingAQuery() {
        var planner = RemoteTmuxRectsQueryPlanner()
        stageAll(1...9, in: &planner)
        // Two of the nine closed or got their own query in the meantime.
        let request = planner.planOwedQueries(afterStreamRead: true) { $0 != 3 && $0 != 8 }
        #expect(request == .windows([1, 2, 4, 5, 6, 7, 9]))
        #expect(planner.owedWindows.isEmpty)
    }

    @Test func layoutsStagedDuringASessionQueryWaitForItsReply() {
        var planner = RemoteTmuxRectsQueryPlanner()
        stageAll(1...10, in: &planner)
        #expect(plan(&planner) == .session(Array(1...10)))
        planner.recordSessionQuerySent(true)
        #expect(planner.isSessionQueryInFlight)
        // Window 3 changes again, and window 11 appears, before the reply lands.
        let owes3 = planner.stage(windowId: 3, layout: key("L3'"), windowQueryInFlight: false)
        let owes11 = planner.stage(windowId: 11, layout: key("L11"), windowQueryInFlight: false)
        #expect(!owes3)
        #expect(!owes11)
        #expect(planner.owedWindows.isEmpty)
        #expect(plan(&planner, afterStreamRead: false) == nil)
        planner.recordSessionQueryResolved()
        #expect(!planner.isSessionQueryInFlight)
        #expect(plan(&planner) == nil)
    }

    @Test func aSessionQueryThatFailedToSendIsNotInFlight() {
        var planner = RemoteTmuxRectsQueryPlanner()
        planner.recordSessionQuerySent(false)
        #expect(!planner.isSessionQueryInFlight)
        let owes = planner.stage(windowId: 1, layout: key("a"), windowQueryInFlight: false)
        #expect(owes)
    }

    @Test func aStreamReadWaitsForOutstandingWindowQueriesButADirectStageDoesNot() {
        var planner = RemoteTmuxRectsQueryPlanner()
        planner.recordWindowQuerySent()
        stageAll(1...2, in: &planner)
        #expect(plan(&planner) == nil)
        #expect(planner.owedWindows == [1, 2])
        stageAll(3...9, in: &planner)
        planner.recordWindowQueryResolved()
        #expect(planner.windowQueriesInFlight == 0)
        // Everything owed across those reads goes out together.
        #expect(plan(&planner) == .session(Array(1...9)))

        planner.recordWindowQuerySent()
        stageAll(20...20, in: &planner)
        #expect(plan(&planner, afterStreamRead: false) == .windows([20]))
    }

    @Test func resolvingMoreWindowQueriesThanWereSentNeverGoesNegative() {
        var planner = RemoteTmuxRectsQueryPlanner()
        planner.recordWindowQueryResolved()
        #expect(planner.windowQueriesInFlight == 0)
        planner.recordWindowQuerySent()
        #expect(planner.windowQueriesInFlight == 1)
    }

    @Test func aWindowMissingFromTheSessionReplyIsAskedAlone() {
        var planner = RemoteTmuxRectsQueryPlanner()
        stageAll(1...10, in: &planner)
        _ = plan(&planner)
        planner.recordSessionQuerySent(true)
        planner.recordSessionQueryResolved()
        // Window 5 is owed again from a direct stage; asking for it alone settles that
        // debt so it does not also go out with the next plan.
        let owes5 = planner.stage(windowId: 5, layout: key("L5'"), windowQueryInFlight: false)
        #expect(owes5)
        let present = planner.sessionReplyStep(windowId: 4, inReply: true, windowQueryInFlight: false)
        let presentWithOwnQuery = planner.sessionReplyStep(windowId: 4, inReply: true, windowQueryInFlight: true)
        let missing = planner.sessionReplyStep(windowId: 5, inReply: false, windowQueryInFlight: false)
        let missingWithOwnQuery = planner.sessionReplyStep(windowId: 6, inReply: false, windowQueryInFlight: true)
        #expect(present == .publish)
        #expect(presentWithOwnQuery == .publish)
        #expect(missing == .askAlone)
        #expect(missingWithOwnQuery == .wait)
        #expect(planner.owedWindows.isEmpty)
        #expect(plan(&planner) == nil)
    }

    @Test func aLayoutForgottenAfterItsQueriesFailedIsNotARepeat() {
        var planner = RemoteTmuxRectsQueryPlanner()
        _ = planner.stage(windowId: 9, layout: key("a"), windowQueryInFlight: false)
        _ = plan(&planner)
        // The query and its one retry failed; the pending layout was dropped and the
        // published tree did not come from layout "a".
        planner.forgetLayout(windowId: 9)
        #expect(!planner.isRepeat(key("a"), windowId: 9, hasTree: true))
        let owes = planner.stage(windowId: 9, layout: key("a"), windowQueryInFlight: false)
        #expect(owes)
        #expect(plan(&planner) == .windows([9]))
    }

    @Test func closedAndUnlistedWindowsAreForgotten() {
        var planner = RemoteTmuxRectsQueryPlanner()
        stageAll(1...4, in: &planner)
        planner.forgetWindow(2)
        planner.retainWindows([1, 2, 3])
        #expect(planner.owedWindows == [1, 3])
        #expect(planner.stagedLayout(windowId: 1) == key("L1"))
        #expect(planner.stagedLayout(windowId: 2) == nil)
        #expect(planner.stagedLayout(windowId: 4) == nil)
    }

    @Test func resetForgetsEverythingButKeepsTheThreshold() {
        var planner = RemoteTmuxRectsQueryPlanner(sessionQueryMinimumWindows: 3)
        stageAll(1...3, in: &planner)
        planner.recordSessionQuerySent(true)
        planner.recordSessionQueryResolved()
        planner.recordWindowQuerySent()
        planner.reset()
        #expect(!planner.isSessionQueryInFlight)
        #expect(planner.windowQueriesInFlight == 0)
        #expect(planner.owedWindows.isEmpty)
        #expect(planner.stagedLayout(windowId: 1) == nil)
        stageAll(1...3, in: &planner)
        #expect(plan(&planner) == .session([1, 2, 3]))
    }

    /// A session reply larger than the parser accepts ends the stream. Asking the same thing on the
    /// next stream would end that one too, and the connection would never settle.
    @Test func aStreamThatEndsDuringASessionQueryIsFollowedByWindowQueries() {
        var planner = RemoteTmuxRectsQueryPlanner()
        stageAll(1...9, in: &planner)
        #expect(plan(&planner) == .session(Array(1...9)))
        planner.recordSessionQuerySent(true)

        planner.reset()
        #expect(!planner.isSessionQueryInFlight)
        stageAll(1...9, in: &planner)
        #expect(plan(&planner) == .windows(Array(1...9)))

        // That stream ended with no session query out, so the one after it may share a query again.
        planner.reset()
        stageAll(1...9, in: &planner)
        #expect(plan(&planner) == .session(Array(1...9)))
    }

    @Test func theDefaultThresholdIsEightWindows() {
        #expect(RemoteTmuxRectsQueryPlanner().sessionQueryMinimumWindows == 8)
    }
}
