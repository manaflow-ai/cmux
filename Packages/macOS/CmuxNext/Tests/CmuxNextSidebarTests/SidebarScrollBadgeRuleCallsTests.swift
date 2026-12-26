import AppKit
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A scroll asks Rust no row badge rule for a state it has seen. Each row a scroll brought in asked both rules
/// (`badges`, then `simple` for the glow's tone): two JSON round trips on the main thread per configured row (the
/// benchmark's scroll at 1,500 workspaces: 1,574 bridge calls for 839 row configures, 2026-12-07). The rules are
/// pure, so the list keeps their answers (`WorkspaceRowBadgeRules`).
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarScrollBadgeRuleCallsTests {
    /// The states the rows cycle through: every seventh row is in the same one.
    static let states: [(UnreadState, StatusIndicatorState)] = [
        (.none, .idle), (.dot, .idle), (.count(3), .idle), (.none, .working(progress: nil)), (.count(1), .waiting(kind: .question)),
        (.none, .error), (.dot, .success),
    ]

    private struct Harness {
        var sidebar: SidebarView, window: NSWindow
        var list: SidebarListView { sidebar.list }
    }

    private func make(_ count: Int) -> Harness {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let nodes: [SidebarNode] = (0..<count).map { index in
            var ws = SidebarWorkspace(id: WorkspaceID("badge-\(index)"), title: "badge-\(index)")
            (ws.unread, ws.activity) = Self.states[index % Self.states.count]
            return .workspace(ws)
        }
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], activeWorkspaceID: nil)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 900), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        return Harness(sidebar: sidebar, window: window)
    }

    private func move(_ h: Harness, to y: CGFloat) {
        let clip = h.sidebar.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: y))
        h.sidebar.scrollView.reflectScrolledClipView(clip)
    }

    @Test func aScrollOverSeenStatesAsksRustNoBadgeRule() throws {
        let h = make(400)
        defer { h.window.close() }
        var y: CGFloat = 0
        for _ in 0..<20 { y += 40; move(h, to: y) } // every state has been on screen
        let configures = SidebarPerfCounters.count(.rowConfigures)
        let meter = BridgeByteMeter()
        BridgeByteMeter.$current.withValueInTask(meter) {
            for _ in 0..<60 { y += 40; move(h, to: y) }
        }
        let configured = SidebarPerfCounters.count(.rowConfigures) - configures
        let calls = meter.reading.ops["sidebar.sidebar_row_content"]?.calls ?? 0
        print("SIDEBAR-SCROLL-BADGE-RULES a 2,400 pt scroll: row configures \(configured), bridge calls by op: \(meter.reading.summary.replacingOccurrences(of: "\n", with: "; "))")
        #expect(configured > 20, "the scroll configured \(configured) rows: it brought none in")
        #expect(calls == 0, "a 2,400 pt scroll asked sidebar_row_content \(calls) times for \(configured) row configures")
        // The list's rules were asked once per state seen, not once per row.
        #expect(h.list.rowPool.badgeRules.badges.calls <= Self.states.count)
    }

    /// The kept answers are the rules' answers: every row draws the badge and the tone a fresh call gives.
    @Test func keptAnswersAreTheRulesAnswers() {
        let rules = WorkspaceRowBadgeRules()
        for detailed in [false, true] {
            for _ in 0..<2 { // the second pass reads every answer from the kept ones
                for (unread, activity) in Self.states {
                    let fresh = WorkspaceRowBadges(unread: unread, activity: activity, detailed: detailed)
                    let kept = WorkspaceRowBadges(unread: unread, activity: activity, detailed: detailed, rules: rules)
                    #expect(fresh == kept, "\(unread) \(activity) detailed \(detailed)")
                    #expect(WorkspaceRowBadges.simple(fresh.pending) == WorkspaceRowBadges.simple(kept.pending, rules: rules))
                    #expect(WorkspaceRowView.needsYouTone(fresh) == WorkspaceRowView.needsYouTone(kept, rules: rules))
                }
            }
        }
        #expect(rules.badges.calls == Self.states.count * 2)
        #expect(Self.states.contains { WorkspaceRowBadges(unread: $0.0, activity: $0.1, detailed: false, rules: rules).first != nil })
    }

    /// A row whose state changes shows the new state's badge, from a call the first time and kept after.
    @Test func aChangedStateAsksOnceAndDrawsIt() {
        let rules = WorkspaceRowBadges.self
        let kept = WorkspaceRowBadgeRules()
        let before = rules.init(unread: .none, activity: .working(progress: nil), detailed: true, rules: kept)
        let after = rules.init(unread: .none, activity: .error, detailed: true, rules: kept)
        #expect(before.items == [.working(progress: nil)] && after.items == [.error])
        _ = rules.init(unread: .none, activity: .error, detailed: true, rules: kept)
        #expect(kept.badges.calls == 2)
    }
}
