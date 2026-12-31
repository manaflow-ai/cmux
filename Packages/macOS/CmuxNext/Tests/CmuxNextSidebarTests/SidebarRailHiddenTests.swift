import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// The thin rail follows its model only while it is shown. The container keeps the rail hidden whenever the full
/// sidebar is shown (`SidebarContainerView.syncRail`), and a hidden rail read every change of the model all the
/// same: a walk of every workspace for its marks and a rail layout of them all, to draw nothing (85 ms of a 13 s
/// still under load at 1,500 workspaces, 2026-12-08). A hidden rail reads nothing, and a rail that is shown reads
/// the model as it is then, before its first display.
@MainActor @Suite struct SidebarRailHiddenTests {
    private static func sections(_ count: Int) -> [SidebarSection] {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let nodes = (0..<count).map { SidebarNode.workspace(SidebarWorkspace(id: WorkspaceID("rail-\($0)"), title: "rail-\($0)")) }
        return [SidebarSection(kind: .machine(machine), nodes: nodes)]
    }

    private struct Bench {
        var rail: SidebarRailView, model: SidebarModel, window: NSWindow
    }

    /// A rail 8 pt wide and 600 pt tall in a window that is never ordered in, bound to a model of `count` loose
    /// workspaces: one mark each.
    private static func make(_ count: Int, hidden: Bool) -> Bench {
        _ = NSApplication.shared
        let model = SidebarModel(sections: sections(count), activeWorkspaceID: nil)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 600))
        window.contentView = host
        let rail = SidebarRailView()
        rail.frame = NSRect(x: 0, y: 0, width: 8, height: 600)
        rail.isHidden = hidden
        host.addSubview(rail)
        rail.bind(model)
        return Bench(rail: rail, model: model, window: window)
    }

    private func settle(turns: Int = 2_000, _ done: () -> Bool) async {
        for _ in 0..<turns where !done() { await Task.yield() }
    }

    @Test func aRailBoundWhileHiddenLaysOutNothing() {
        let bench = Self.make(40, hidden: true)
        defer { bench.window.close() }
        #expect(bench.rail.railLayout.ticks.isEmpty, "a hidden rail laid out \(bench.rail.railLayout.ticks.count) marks nobody sees")
    }

    @Test func aRailThatIsShownDrawsTheModelAsItIsThen() {
        let bench = Self.make(40, hidden: true)
        defer { bench.window.close() }
        bench.rail.isHidden = false
        #expect(bench.rail.railLayout.ticks.count == 40, "shown, the rail has \(bench.rail.railLayout.ticks.count) marks of 40 workspaces")
        bench.rail.isHidden = true
        bench.model.setSections(Self.sections(55))
        // No turn of the main actor passes between the change and the next line: what the rail shows is what it read
        // when it was shown, not what a follower brought later.
        bench.rail.isHidden = false
        #expect(bench.rail.railLayout.ticks.count == 55, "shown again, the rail has \(bench.rail.railLayout.ticks.count) marks of 55 workspaces")
    }

    /// Two rails on one model: the shown one follows a change, the hidden one does not, and shows it when unhidden.
    @Test func aHiddenRailDoesNotFollowWhileAShownOneDoes() async {
        let bench = Self.make(40, hidden: false)
        defer { bench.window.close() }
        let shown = bench.rail
        let hidden = SidebarRailView()
        hidden.frame = NSRect(x: 20, y: 0, width: 8, height: 600)
        bench.window.contentView?.addSubview(hidden)
        hidden.bind(bench.model)
        #expect(hidden.railLayout.ticks.count == 40, "a shown rail reads its model when bound")
        hidden.isHidden = true
        bench.model.setSections(Self.sections(55))
        await settle { shown.railLayout.ticks.count == 55 }
        #expect(shown.railLayout.ticks.count == 55, "a shown rail follows its model: \(shown.railLayout.ticks.count) marks of 55")
        await settle(turns: 200) { false } // the hidden rail's turns too, were it following
        #expect(hidden.railLayout.ticks.count == 40, "a hidden rail followed the model: it laid out \(hidden.railLayout.ticks.count) marks nobody sees")
        hidden.isHidden = false
        #expect(hidden.railLayout.ticks.count == 55, "shown again, the rail has \(hidden.railLayout.ticks.count) marks of 55 workspaces")
    }

    /// A rail hidden by an ancestor stops too, and reads the model when the ancestor shows it.
    @Test func aRailUnderAHiddenAncestorLaysOutNothingUntilShown() {
        let bench = Self.make(40, hidden: false)
        defer { bench.window.close() }
        let host = bench.rail.superview
        host?.isHidden = true
        bench.model.setSections(Self.sections(55))
        host?.isHidden = false
        #expect(bench.rail.railLayout.ticks.count == 55, "shown by its ancestor, the rail has \(bench.rail.railLayout.ticks.count) marks of 55 workspaces")
    }
}
