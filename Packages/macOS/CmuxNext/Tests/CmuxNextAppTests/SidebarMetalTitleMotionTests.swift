import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// A visible row's title changes on screen as in today's list, with the Metal list on: a rename rolls the old words out and
/// the new in, and a first title over the loading bar crossfades in (`WorkspaceRowView.configure`, from `lastTitle`).
///
/// Regression (verifier-1, item 3): a row that turned live showed a view dequeued for it, whose `prepareForReuse` had
/// cleared `lastTitle`, so the shown view drew the new title at once; and a template taken from another row did not roll
/// either, so the row never turned live.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalTitleMotionTests {
    /// What the row's shown view does in the turns after its title changes.
    private struct Seen: Equatable {
        var shows = false
        var rollsFrom: String?
        var arrives = false
    }

    @Test(.enabled(if: NSScreen.main != nil, "a title rolls only on a screen: run on a GUI host")) func aVisibleRowsRenameRollsOnItsShownViewAsInTodaysList() async throws {
        let old = try await rename(metal: false)
        let metal = try await rename(metal: true)
        print("METALTITLE old=\(old) metal=\(metal)")
        try #require(old.rollsFrom != nil, "today's list did not roll the rename (motion is off here): the test would say nothing")
        #expect(metal == old, "the Metal list's shown row did \(metal), today's list \(old)")
    }

    @Test(.enabled(if: NSScreen.main != nil, "a title arrives only on a screen: run on a GUI host")) func aFirstTitleOverTheLoadingBarArrivesAsInTodaysList() async throws {
        let old = try await rename(metal: false, from: "", motion: "crossfade")
        let metal = try await rename(metal: true, from: "", motion: "crossfade")
        print("METALARRIVAL old=\(old) metal=\(metal)")
        try #require(old.arrives, "today's list did not cross a first title in (motion is off here): the test would say nothing")
        #expect(metal == old, "the Metal list's shown row did \(metal), today's list \(old)")
    }

    /// Titles a visible, unhovered, unselected row `from`, then renames it, and says what the row's shown view does.
    private func rename(metal on: Bool, from: String = "Fix the login redirect", motion: String? = nil) async throws -> Seen {
        let store = TunableStore.shared
        store.activate(file: nil)
        store.register(SidebarTunables.all)
        let key = SidebarTunables.workspaceTitleMotion.key
        let previous = store.override(key)
        Motion.reduceMotionOverride = false
        store.set(key, motion.map { TunableValue.choice($0) })
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
            store.set(key, previous)
            Motion.reduceMotionOverride = nil
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, on)
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        let list = subject.list
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(3).first?.id, "no workspace on screen")
        let row = SidebarRowKey.workspace(WorkspaceID(id))
        list.setHovered(nil)
        subject.apply([.status(id: id, .idle), .title(id: id, from)])
        // Past the status change's own motion (a failed mark settling to idle), so the row is still when it is renamed.
        var turns = 0
        repeat {
            await settle(subject)
            turns += 1
        } while turns < 80 && (turns < 4 || list.metal.map { $0.liveRows.contains(row) } == true)
        try #require(list.hoveredKey != row && list.selectedRowKey != row, "the row is hovered or selected")
        if on, let metal = list.metal {
            try #require(!metal.liveRows.contains(row), "the row is live before its title changes")
        }

        subject.apply([.title(id: id, "Renamed by an agent")])
        await settle(subject)
        var seen = Seen()
        guard let view = list.rowViews[row] as? WorkspaceRowView else { return seen }
        seen.shows = view.layer?.isHidden == false && !view.isHidden
        seen.rollsFrom = Self.rollOut(view)
        seen.arrives = view.titleArrivalActive || view.title.layer?.animation(forKey: "workspace-title-motion") != nil
        return seen
    }

    /// The old words a roll draws beside the new while it runs (`MotionGate.rollTitle`), if one runs.
    private static func rollOut(_ row: WorkspaceRowView) -> String? {
        let out = row.title.layer?.sublayers?.compactMap { $0 as? ChromeTextLayer }.first { $0.name == MotionGate.rollOutName }
        return out?.string
    }

    /// Runs `seconds` of the main run loop: `RunLoop.run(until:)` cannot be called from an async function itself.
    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// One turn of the app, the main queue drained, and the Metal list flushed and drawn.
    private func settle(_ subject: SidebarListBenchSubject) async {
        SidebarMetalPinTests.show(subject)
        Self.spin(0.02)
        try? await Task.sleep(for: .milliseconds(10))
        guard let metal = subject.list.metal else { return }
        metal.flush()
        metal.view.engine.advance(to: CACurrentMediaTime())
        _ = metal.view.surface.renderImage()
        metal.flush()
    }
}
