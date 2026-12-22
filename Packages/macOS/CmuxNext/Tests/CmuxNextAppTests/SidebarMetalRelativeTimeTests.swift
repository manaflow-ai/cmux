import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// Relative row times (`sidebar.relativeTimestamps`: `5m`) age on a quiet list with the Metal list on as in today's
/// list: as a minute turns the list reloads (`scheduleRelativeTimesTick`), the row's content reads the new age, and the
/// Metal row is drawn again from it (its inputs hold the row's content, `SidebarMetalList.inputs(of:in:)`).
///
/// Verifier-1, item 4 asked whether a Metal row ticks with no model change: this crosses a minute with none.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalRelativeTimeTests {
    @Test func aRelativeTimeTurnsWithTheMinuteAsInTodaysList() async throws {
        let old = try await ages(metal: false)
        let metal = try await ages(metal: true)
        print("METALAGE old=\(old) metal=\(metal)")
        try #require(old.before != nil && old.before != old.after, "today's row showed no age that turned: the test would say nothing")
        #expect(metal.before == old.before && metal.after == old.after,
                "the Metal row read \(metal), today's row \(old)")
        #expect(metal.redrawn, "the Metal row was not drawn again as the minute turned")
    }

    private struct Ages: CustomStringConvertible {
        var before: String?, after: String?, redrawn = true
        var description: String { "\(before ?? "nil") -> \(after ?? "nil")" }
    }

    /// The age a visible row shows a few seconds past a minute, and after the minute turns with no model change.
    private func ages(metal on: Bool) async throws -> Ages {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        let clock = SidebarRowPatchOptions.clock
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
            SidebarRowPatchOptions.clock = clock
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, on)
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        let list = subject.list
        let model = subject.model
        let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 + 10)
        SidebarRowPatchOptions.clock = { start }
        (model.expanded, model.showsTimestamps, model.relativeTimestamps) = (true, true, true)
        let id = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(2).first?.id, "no workspace on screen")
        let key = SidebarRowKey.workspace(WorkspaceID(id))
        var workspace = try #require(list.workspaces[WorkspaceID(id)], "no workspace \(id)")
        workspace.lastActivity = start.addingTimeInterval(-5 * 60 - 5)
        _ = model.patchWorkspaces([workspace])
        list.setHovered(nil)
        list.reload(animated: false)
        for _ in 0..<4 { await settle(subject) }

        func shown() -> String? {
            if let metal = list.metal { return (metal.templates.existing(key) as? WorkspaceRowView)?.timeText }
            return (list.rowViews[key] as? WorkspaceRowView)?.timeText
        }
        var ages = Ages(before: shown())
        let drawn = list.metal?.counters.rowsDrawn ?? 0
        // The minute turns: the list's tick reloads it (`scheduleRelativeTimesTick`), with nothing else changed.
        SidebarRowPatchOptions.clock = { start.addingTimeInterval(60) }
        list.reload(animated: false)
        for _ in 0..<4 { await settle(subject) }
        ages.after = shown()
        if let metal = list.metal {
            ages.redrawn = metal.counters.rowsDrawn > drawn && metal.drawnInputs[key] == metal.inputs(of: key, in: list)
        }
        return ages
    }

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
