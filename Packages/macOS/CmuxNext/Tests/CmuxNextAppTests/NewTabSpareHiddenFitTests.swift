import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// RESIZE MAIN BUDGET (cmux-ad m16 item 5; coordinator's rule: hidden work is model only during a motion, then one
/// layout at the final size). The parked New Tab spare followed its target pane's size 120 ms after each pane resize
/// (`fitSettle`); a key resize's spring outlasts that, so the fit (a hidden web page laid out at the new size,
/// `PageOffscreenParking.fit`) ran in a motion frame: 3.6 ms of main thread in the p99 frames of the 4-terminal key resize
/// (Time Profiler of job ed08902c). A spare that keeps its old size instead shows no cover on the next Cmd-T (review of
/// #36266). Now the spare takes its pane's size in one background fit once the app rested (`AgentPaneParkedSpares`: the pool's
/// quiet after the last layout change, with no input, open or layout motion under way).
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewTabSpareHiddenFitTests {
    /// Two key resizes in a split, the second right after the first landed: the parked spare is never laid out while
    /// the layout moves, and is at its pane's final size once the second lands, before any Cmd-T. Each spring's frames
    /// are judged against the size the spare had when its key came: a fit while the layout was still between the two
    /// (the first landing's, `fitSettle` after it) is the designed one, not a layout in motion.
    @Test func aKeyResizeFitsNoParkedSpareInItsFramesAndTheSpareIsAtThePanesSizeAfterItLands() async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "cn-spare-motion-fit")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            let (window, first) = try await NewTabOpenFramesTests.focusedPane(services)
            let controller = try #require(services.windows.active)
            let folder = try NewTabRapidPairTests.folder()
            var rig: NewTabRapidPairTests.Rig?
            defer { NewTabRapidPairTests.cleanUp(services, rig, folder) }
            #expect(services.registry.perform("splitRight", invocation: ActionInvocation(origin: .user)))
            try await PasswordManagerRouteTests.until({ controller.focusedPane != nil && controller.focusedPane !== first },
                                                      report: { "the split never took the focus" })
            let pane = try #require(controller.focusedPane)
            let layout = try #require(controller.content?.layoutView)
            try await PasswordManagerRouteTests.until({ !layout.isInLayoutMotion }, report: { "the split never landed" })
            rig = try await NewTabRapidPairTests.filledPool(services, window: window, folder: folder)
            let spare = try #require(services.newTabSpares.spare?.view)
            try await PasswordManagerRouteTests.until({ spare.frame.size == NewTabSparePool.newTabContentSize(in: pane) },
                                                      report: { "the spare \(spare.frame.size) never took its pane's size before the presses" })

            // Every frame of the two springs: the spare's size, while the layout moves.
            var sizesInMotion: [CGSize] = []
            var sawMotion = false
            var start = spare.frame.size
            let watch = layout.observeOverlaySync {
                guard layout.isInLayoutMotion else { return }
                sawMotion = true
                if spare.frame.size != start, sizesInMotion.last != spare.frame.size { sizesInMotion.append(spare.frame.size) }
            }
            defer { watch.cancel() }
            // Per key: the spare's size in its turn, then the pane's content and the spare's size once it landed.
            var steps: [String] = []
            for action in ["resizePaneLeft", "resizePaneRight"] as [ActionID] {
                start = spare.frame.size // in the key's turn: the layout is still until the action springs
                #expect(services.registry.perform(action, invocation: ActionInvocation(origin: .user)), "\(action) was refused")
                try await PasswordManagerRouteTests.until({ layout.isInLayoutMotion }, within: .seconds(2), report: { "\(action) did not spring" })
                try await PasswordManagerRouteTests.until({ !layout.isInLayoutMotion }, within: .seconds(3), report: { "\(action) never landed" })
                steps.append("\(action): spare \(start), landed pane \(NewTabSparePool.newTabContentSize(in: pane)) spare \(spare.frame.size)")
            }
            #expect(sawMotion, "no frame of the springs was seen")
            #expect(sizesInMotion.isEmpty, "the hidden spare was laid out while the layout moved: \(start) -> \(sizesInMotion); \(steps)")
            try await PasswordManagerRouteTests.until({ spare.frame.size == NewTabSparePool.newTabContentSize(in: pane) }, within: .seconds(6),
                                                      report: { "after the landing the spare is \(spare.frame.size), its pane's content is \(NewTabSparePool.newTabContentSize(in: pane)); \(steps)" })
        }
    }

    /// A window resize (no spring): the spare takes its pane's new size before the next Cmd-T, which shows it at that size
    /// with no refit in its turn. The key must take the pool's spare: the tab of a New Tab key takes the view of an
    /// untouched New Tab page first (`AgentTabStore.idlePage`), and the app starts on one, so the row counts each
    /// New Tab page of the app as used before its key (`NewTabOpenFramesTests.useEachNewTabPage`). Without that the
    /// key took no spare, and the row's check of a refit said nothing.
    ///
    /// `used` false, the second form (`NewTabHoldMovesItsPageTests.theIdlePage`): the New Tab page that the pane shows
    /// stays untouched. Want: after the same window resize the key's tab takes that page's view, the open's record
    /// says no refit, and the view has the same size one frame after the key as before it (its pane laid it out at
    /// the resize; the take changes no size).
    @Test(arguments: [true, false]) func afterAWindowResizeTheSpareIsAtThePanesSizeAndCmdTTakesItWithNoRefit(used: Bool) async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "cn-spare-resize-fit")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            let (window, pane) = try await NewTabOpenFramesTests.focusedPane(services)
            let folder = try NewTabRapidPairTests.folder()
            var rig: NewTabRapidPairTests.Rig?
            defer { NewTabRapidPairTests.cleanUp(services, rig, folder) }
            rig = try await NewTabRapidPairTests.filledPool(services, window: window, folder: folder)
            let pool = services.newTabSpares
            let spare = try #require(pool.spare?.view)
            let content = try #require(window.contentView)
            window.setContentSize(NSSize(width: content.bounds.width - 240, height: content.bounds.height - 120))
            content.layoutSubtreeIfNeeded()
            let size = NewTabSparePool.newTabContentSize(in: pane)
            try #require(size != spare.frame.size, "the pane kept the spare's size (\(size)): nothing to follow")
            try await PasswordManagerRouteTests.until({ spare.frame.size == size }, within: .seconds(6),
                                                      report: { "the spare is \(spare.frame.size), its pane's content is \(size)" })
            let openings = pool.openings.count
            if !used {
                let idle = try await NewTabHoldMovesItsPageTests.theIdlePage(of: pane, services)
                let atTheKey = idle.frame.size, left = pane.currentTabKey
                NewTabPage.open(in: pane, seed: nil)
                let key = NewTabHoldMovesItsPageTests.afterAKey(in: pane, left: left, services, openings: openings)
                await NewTabPageAtItsFrameTests.frame(services)
                print("""
                    NewTabSpareHiddenFitTests: the second form, a New Tab key after a window resize from an untouched New Tab page: \
                    the new tab took that page's view: \(key.took === idle); the open's record says `idle`: \
                    \(key.record.map { String($0.idle) } ?? "no record"), `refit`: \(key.record.map { String($0.refit) } ?? "no record"); \
                    the view's size at the key: \(atTheKey), one frame after it: \(idle.frame.size); the pane's content size for a \
                    New Tab page: \(size); the pool kept its page: \(pool.spare?.view === spare)
                    """)
                #expect(key.took === idle, "the new tab did not take the page view of the untouched New Tab page that its pane showed")
                #expect(key.record?.idle == true && key.record?.refit == false, "the record of an open that took an idle page view does not say `idle` and no refit")
                #expect(idle.frame.size == atTheKey, "the page view that the new tab took changed its size at the take: \(atTheKey) -> \(idle.frame.size)")
                return
            }
            NewTabOpenFramesTests.useEachNewTabPage(services)
            NewTabPage.open(in: pane, seed: nil)
            #expect(pool.spare?.view !== spare, "Cmd-T did not take the parked spare: the row's check of a refit says nothing")
            let opened = try #require(pool.openings.dropFirst(openings).first, "Cmd-T recorded no opening")
            #expect(opened.spare, "Cmd-T loaded cold instead of taking the parked spare")
            #expect(!opened.refit, "Cmd-T found the spare at another size than its pane's")
        }
    }

    /// Review 2 of #36266 (finding 1): pane resizes with no spring (a sidebar drag or reveal, a window resize in steps)
    /// change the pane's size in every frame and the layout is still all the while. The hidden spare is laid out once, at
    /// the last size, after the sizes settle; not once per frame (that would be the per-frame hidden-page cost again).
    @Test func paneResizesWithNoSpringInEveryFrameFitTheSpareOnceAtTheLastSize() async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "cn-spare-steps-fit")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            let (window, pane) = try await NewTabOpenFramesTests.focusedPane(services)
            let folder = try NewTabRapidPairTests.folder()
            var rig: NewTabRapidPairTests.Rig?
            defer { NewTabRapidPairTests.cleanUp(services, rig, folder) }
            rig = try await NewTabRapidPairTests.filledPool(services, window: window, folder: folder)
            let spare = try #require(services.newTabSpares.spare?.view)
            try await PasswordManagerRouteTests.until({ spare.frame.size == NewTabSparePool.newTabContentSize(in: pane) },
                                                      report: { "the spare \(spare.frame.size) never took its pane's size before the steps" })
            let content = try #require(window.contentView)
            let base = content.bounds.size
            var sizes: [CGSize] = [spare.frame.size]
            func note() { if sizes.last != spare.frame.size { sizes.append(spare.frame.size) } }
            // Eight steps one display frame or two apart (well inside the settle), as a drag's events come.
            for step in 1...8 {
                window.setContentSize(NSSize(width: base.width - CGFloat(step) * 24, height: base.height))
                content.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(16)) // test harness wait: one frame between steps, as a drag
                note()
            }
            let final = NewTabSparePool.newTabContentSize(in: pane)
            try await PasswordManagerRouteTests.until({ note(); return spare.frame.size == final }, within: .seconds(6),
                                                      report: { "the spare is \(spare.frame.size), its pane's content is \(final)" })
            #expect(sizes.count == 2, "the hidden spare was laid out \(sizes.count - 1) times for one series of steps: \(sizes)")
        }
    }

    /// Review 2 of #36266 (finding 2): work held for a still layout runs when a spring lands, also when the landing frame
    /// changes no pane's size (nothing else asks again). Before, the landing asked while its own flag still said
    /// "moving", so the work waited for the next unrelated change.
    @Test func stillWorkHeldDuringASpringRunsWhenTheSpringLands() async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            let (_, first) = try await NewTabOpenFramesTests.focusedPane(services)
            let controller = try #require(services.windows.active)
            #expect(services.registry.perform("splitRight", invocation: ActionInvocation(origin: .user)))
            try await PasswordManagerRouteTests.until({ controller.focusedPane != nil && controller.focusedPane !== first },
                                                      report: { "the split never took the focus" })
            let layout = try #require(controller.content?.layoutView)
            try await PasswordManagerRouteTests.until({ !layout.isInLayoutMotion }, report: { "the split never landed" })
            let queue = FrameBatchQueue(owner: "NewTabSpareHiddenFitTests.still", budgeted: .background, on: services.mainWork)
            var ranInMotion = false
            var ran = false
            // The spring's own start and landing, as the layout says them (`observeLayoutMotion`), never a clock. The
            // work is asked in the turn the motion starts, so it is held by this spring whatever the Mac's load.
            var sprang = false
            var landed = false
            var askedInMotion = false
            let motion = layout.observeLayoutMotion { moving in
                if moving, !sprang {
                    sprang = true
                    askedInMotion = layout.isInLayoutMotion
                    layout.whenStill("NewTabSpareHiddenFitTests.still", on: queue) {
                        ran = true
                        ranInMotion = layout.isInLayoutMotion
                    }
                } else if !moving, sprang {
                    landed = true
                }
            }
            defer { motion.cancel() }
            // A key resize moves nothing until the daemon has made the split's pane (`LayoutHandleMap.sendsNow`: the pane
            // the app shows first names nothing there), so one press in the split's own turn is refused quietly and no
            // spring starts: this row was red by that, where the suite's first row, whose key comes seconds after its
            // split, sprang. The key is pressed again while the layout is still, until one press springs.
            // Upper limits only: each wait ends at the layout's own word.
            try await PasswordManagerRouteTests.until({
                if !sprang, !layout.isInLayoutMotion {
                    services.registry.perform("resizePaneLeft", invocation: ActionInvocation(origin: .user))
                }
                return sprang
            }, within: .seconds(30), report: { "no press sprang: the key was refused until the wait ended" })
            try #require(askedInMotion, "fixture: the work was asked while the layout was still, so no spring held it")
            try await PasswordManagerRouteTests.until({ landed }, within: .seconds(30), report: { "the press never landed" })
            try await PasswordManagerRouteTests.until({ ran }, within: .seconds(30), report: { "the held work never ran after the landing" })
            #expect(!ranInMotion, "the held work ran while the layout moved")
        }
    }
}
