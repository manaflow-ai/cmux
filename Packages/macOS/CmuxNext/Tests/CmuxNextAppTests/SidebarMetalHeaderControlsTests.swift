import AppKit
import CmuxMetalListCore
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Metal
import QuartzCore
import Testing

/// A group header's +, more and unpin buttons show their hover and pressed looks with the Metal list on, as on today's
/// list: while one is lit, the header's own view draws it (`isLit`, `GroupHeaderRowView.controlsLit`).
///
/// Regression (verifier-1, item 11): only a workspace row's controls lit its row. A header button pressed while the
/// pointer moved on to another row, or the more button lit for its open editor, drew from the header's template,
/// which shows no press, while today's list shows the header's own view.
@MainActor @Suite(.serialized, .closesItsWindows, .enabled(if: MTLCreateSystemDefaultDevice() != nil, "the Metal list needs a GPU"))
struct SidebarMetalHeaderControlsTests {
    @Test func aPressedHeaderButtonShowsTheHeadersOwnViewUntilItIsReleased() async throws {
        let host = SidebarListBenchHost()
        let subject = host.current().subject
        defer {
            subject.hostView.window?.close()
            SidebarMetalList.force(subject.list, false)
        }
        _ = ListBenchAppearance.settle("light", view: subject.hostView)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        SidebarMetalList.force(subject.list, true)
        let metal = try #require(subject.list.metal, "the Metal list did not attach")
        subject.load(try #require(ListFixture.named("n50"), "no n50 fixture"))
        SidebarMetalPinTests.show(subject)
        try SidebarMetalStuckFoldTests.settleHost(subject)
        await settle(metal, subject)

        let list = subject.list
        let clip = try #require(list.enclosingScrollView?.contentView.bounds, "the list has no clip")
        let header = try #require(list.displayed.rows.first { row in
            if case .group = row.key, list.stuckHeader?.key != row.key { return list.frame(for: row).intersects(clip) }
            return false
        }?.key, "no group header on screen")
        let other = try #require(subject.visibleWorkspaces().filter { !$0.pinned }.dropFirst(2).first?.id, "no workspace on screen")
        func headerView() throws -> GroupHeaderRowView {
            try #require(list.rowViews[header] as? GroupHeaderRowView, "the hovered header has no view of its own")
        }
        func shows(_ view: GroupHeaderRowView) -> Bool { view.layer?.isHidden == false && !view.isHidden }

        for name in ["+", "more"] {
            list.setHovered(header)
            await settle(metal, subject)
            let view = try headerView()
            #expect(shows(view), "the hovered header is not drawn by its own view")
            let hover = name == "+" ? view.addButton.hover : view.moreButton.hover
            hover.state.pressed = true
            // The pointer goes on to a workspace row while the button is held.
            list.setHovered(.workspace(WorkspaceID(other)))
            // Past any fade the hover or press started on the header's view: only the lit button keeps it live now.
            await settleUntilItsFadesEnd(view, metal, subject)
            print("METALHEADERPRESS \(name) lit=\(view.controlsLit) live=\(metal.liveRows.contains(header)) shows=\(shows(view))")
            #expect(list.rowViews[header] === view, "the header lost its view while its \(name) button was pressed")
            #expect(metal.liveRows.contains(header), "a pressed \(name) button did not make its header live")
            #expect(shows(view), "the header's own view does not show while its \(name) button is pressed")

            hover.state.pressed = false
            list.setHovered(nil)
            await settleUntilStill(metal, subject, header)
            #expect(!metal.liveRows.contains(header), "the header stayed live after its \(name) button was released")
            #expect(list.rowViews[header]?.layer?.isHidden != false, "the header's own view still shows over the header the Metal list draws")
        }

        // The editor open: its more button stays lit though the pointer left (`GroupHeaderRowView.isEditing`).
        list.setHovered(header)
        await settle(metal, subject)
        let view = try headerView()
        view.moreButton.showsMenu = true
        list.setHovered(nil)
        await settleUntilItsFadesEnd(view, metal, subject)
        #expect(metal.liveRows.contains(header), "an open editor's lit more button did not keep its header live")
        #expect(view.controlsLit, "the more button of an open editor is not lit")
        #expect(list.rowViews[header] === view && shows(view), "the header's own view does not show while its editor is open")
        view.moreButton.showsMenu = false
        await settleUntilStill(metal, subject, header)
        #expect(metal.view.engine.lastFrame.blankRows == 0, "a visible row drew nothing")
    }

    /// Settles until nothing that ends moves on `view` (a hover or press fill fading), so the row stays live only for what
    /// still lights it. The turn cap only stops a view that never settles.
    private func settleUntilItsFadesEnd(_ view: NSView, _ metal: SidebarMetalList, _ subject: SidebarListBenchSubject) async {
        var turns = 0
        repeat {
            await settle(metal, subject)
            turns += 1
        } while turns < 2 || (view.layer.map { Self.fades($0, now: CACurrentMediaTime()) } == true && turns < 400)
    }

    /// Whether an animation that ends (not a repeating one) still runs under `layer`.
    private static func fades(_ layer: CALayer, now: CFTimeInterval) -> Bool {
        for key in layer.animationKeys() ?? [] {
            guard let animation = layer.animation(forKey: key) else { continue }
            let end = SidebarMetalList.end(of: animation, on: layer, now: now)
            if end.isFinite, end > now { return true }
        }
        return layer.sublayers?.contains { fades($0, now: now) } == true
    }

    /// Settles until `key`'s row is no longer live (its animations ended and the list's timer drew it again), at most 2 s.
    private func settleUntilStill(_ metal: SidebarMetalList, _ subject: SidebarListBenchSubject, _ key: SidebarRowKey) async {
        var turns = 0
        repeat {
            await settle(metal, subject)
            turns += 1
        } while turns < 40 && metal.liveRows.contains(key)
    }

    private static func spin(_ seconds: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    /// One turn of the app, the main queue drained, and the Metal list flushed and drawn.
    private func settle(_ metal: SidebarMetalList, _ subject: SidebarListBenchSubject) async {
        SidebarMetalPinTests.show(subject)
        Self.spin(0.03)
        try? await Task.sleep(for: .milliseconds(20))
        metal.flush()
        metal.view.engine.advance(to: CACurrentMediaTime())
        _ = metal.view.surface.renderImage()
        metal.flush()
    }
}
