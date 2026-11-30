import AppKit
@testable import CmuxNextApp
import CmuxNextDesignTokens
import CmuxNextSidebar
import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// Hang 7ff83e3724 (cmuxterm-hq#42822): Leo's NIGHTLY spent 10-17 s in `-[NSISEngine optimize]` under the window's
/// `updateConstraintsIfNeeded`, no cmux frame on the stack. An engine that slow holds far more constraints than the
/// window draws, so some session event adds constraints it never removes. This census repeats each event a window
/// sees all day and requires the window's constraint count to stay flat: one repetition's growth, times a day's
/// repetitions, is the hang.
@MainActor @Suite(.serialized, .closesItsWindows) struct WindowConstraintCensusTests {
    static let rounds = 200

    /// Every constraint the window's view tree holds (each view's own list, which is where AppKit keeps active ones).
    static func census(_ view: NSView) -> Int {
        view.constraints.count + view.subviews.reduce(0) { $0 + census($1) }
    }

    /// The window's constraints per view class, largest first (names the grower when a check fails).
    static func byClass(_ root: NSView) -> [(String, Int)] {
        var counts: [String: Int] = [:]
        func walk(_ view: NSView) {
            counts[String(describing: type(of: view)), default: 0] += view.constraints.count
            view.subviews.forEach(walk)
        }
        walk(root)
        return counts.sorted { $0.value > $1.value }.prefix(8).map { ($0.key, $0.value) }
    }

    static func workspace(tabs: Int) -> (WorkspaceContentView, TabStripModel) {
        let items = (0..<tabs).map { TabItem(id: TabID("t\($0)"), title: "tab \($0)") }
        let model = TabStripModel(tabs: items, selectedID: items.first?.id)
        let layout = NSView()
        let view = WorkspaceContentView(layoutView: layout, bar: TabStripView(model: model))
        return (view, model)
    }

    /// Runs `step` `rounds` times after a warm-up of 3 and returns the counts (after warm-up, after the rounds).
    static func measure(_ name: String, _ root: WindowRootView, _ step: (Int) -> Void) -> (before: Int, after: Int) {
        for index in 0..<3 { step(index); root.layoutSubtreeIfNeeded() }
        let before = census(root)
        for index in 0..<rounds { step(index); root.layoutSubtreeIfNeeded() }
        let after = census(root)
        let top = byClass(root).map { "\($0.0)=\($0.1)" }.joined(separator: " ")
        print("constraint-census \(name): before=\(before) after=\(after) growth=\(after - before) per-round=\(Double(after - before) / Double(rounds)) top: \(top)")
        return (before, after)
    }

    @Test func sessionEventsKeepTheWindowsConstraintCountFlat() {
        let (window, root) = WorkspaceSwitchRedrawHoldTests.root()
        defer { window.close() }
        let (a, aTabs) = Self.workspace(tabs: 3), (b, _) = Self.workspace(tabs: 2)
        WorkspaceSwitchRedrawHoldTests.show(a, in: root)
        WorkspaceSwitchRedrawHoldTests.show(b, in: root)
        var results: [(String, Int, Int)] = []
        func run(_ name: String, _ step: (Int) -> Void) {
            let (before, after) = Self.measure(name, root, step)
            results.append((name, before, after))
        }
        run("workspace switch") { root.show($0 % 2 == 0 ? a : b) }
        root.show(a)
        run("tab add/close") { index in
            if index % 2 == 0 {
                aTabs.tabs.append(TabItem(id: TabID("x\(index)"), title: "extra \(index)"))
            } else {
                aTabs.tabs.removeLast()
            }
        }
        run("sidebar toggle") { root.sidebarHidden = $0 % 2 == 0 }
        root.sidebarHidden = false
        run("sidebar style") { index in
            root.sidebar.model.style = index % 2 == 0 ? .rail : .standard
            root.applySidebarRail()
        }
        root.sidebar.model.style = .standard
        root.applySidebarRail()
        run("sidebar side") { root.sidebarSide = $0 % 2 == 0 ? .right : .left }
        root.sidebarSide = .left
        run("page presentation") { root.presentsPage = $0 % 2 == 0 }
        root.presentsPage = false
        run("theme tokens") { _ in root.applyTokens() }
        run("appearance") { window.appearance = NSAppearance(named: $0 % 2 == 0 ? .darkAqua : .aqua) }
        run("main pane") { _ in root.applyMainPane() }
        run("window resize") { window.setContentSize(NSSize(width: 900 + CGFloat($0 % 7) * 40, height: 600 + CGFloat($0 % 5) * 30)) }
        run("empty workspace") { a.showEmpty($0 % 2 == 0 ? NSView() : nil) }
        a.showEmpty(nil)

        for (name, before, after) in results {
            // A flat window ends where it started; a few constraints of slack for a view built once on first use.
            #expect(after - before <= 8, "\(name) grew the window's constraints \(before) -> \(after) over \(Self.rounds) rounds")
        }
    }
}
