import AppKit
@testable import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Regression proof for sidebar indicator priority:
/// when a workspace is both unread and working (whether plain or via OSC 7501 `activityFromProgram`),
/// the sidebar shows ONLY the unread blue dot (unread takes priority, never a dot inside a spinner).
/// Working-only keeps the spinner, idle shows nothing, and error / needs-you still outrank both.
@MainActor @Suite(.serialized) struct SidebarUnreadPriorityTests {
    private static let idleRow = WorkspaceID("up-idle")
    private static let unreadOnly = WorkspaceID("up-unread")
    private static let workingOnly = WorkspaceID("up-working")
    private static let busyOnly = WorkspaceID("up-busy")
    private static let plainBusyUnread = WorkspaceID("up-plain-busy-unread")
    private static let programBusyUnread = WorkspaceID("up-program-busy-unread")
    private static let busyProgressUnread = WorkspaceID("up-busy-progress-unread")
    private static let errorUnread = WorkspaceID("up-error")
    private static let waitingUnread = WorkspaceID("up-waiting")
    private static let programErrorUnread = WorkspaceID("up-program-error")
    private static let programWaitingUnread = WorkspaceID("up-program-waiting")
    private static let openGroup = GroupID("up-open-group")
    private static let collapsedBusyUnreadGroup = GroupID("up-collapsed-busy-unread")
    private static let collapsedWorkingGroup = GroupID("up-collapsed-working")
    private static let pinnedBusyUnread = LayoutItemID("up-pinned-busy-unread")
    private static let pinnedDirectBusyUnread = LayoutItemID("up-pinned-direct-busy-unread")
    private static let pinnedWorkingOnly = LayoutItemID("up-pinned-working-only")

    private static func makeSidebar(style: SidebarRowBadgeStyle = .corner) -> SidebarView {
        let idle = SidebarWorkspace(id: idleRow, title: "Idle workspace", agentWorking: false,
                                    kind: .terminal, unread: .none, activity: .idle)
        let unread = SidebarWorkspace(id: unreadOnly, title: "Unread workspace", agentWorking: false,
                                      kind: .terminal, unread: .dot, activity: .idle)
        let working = SidebarWorkspace(id: workingOnly, title: "Working workspace", agentWorking: true,
                                       kind: .terminal, unread: .none, activity: .working)
        let busy = SidebarWorkspace(id: busyOnly, title: "Busy workspace", agentWorking: true,
                                    kind: .terminal, unread: .none, activity: .busy(progress: 0.5))
        let plain = SidebarWorkspace(id: plainBusyUnread, title: "Latency", agentWorking: true,
                                     kind: .terminal, unread: .count(2), activity: .working)
        var program = SidebarWorkspace(id: programBusyUnread, title: "Latency (OSC 7501)", agentWorking: true,
                                       kind: .terminal, unread: .dot, activity: .working)
        program.activityFromProgram = true
        var busyProg = SidebarWorkspace(id: busyProgressUnread, title: "Busy + unread", agentWorking: true,
                                        kind: .terminal, unread: .dot, activity: .busy(progress: 0.4))
        busyProg.activityFromProgram = true
        let errored = SidebarWorkspace(id: errorUnread, title: "Failed deploy", agentWorking: false,
                                       kind: .terminal, unread: .dot, activity: .error)
        let waiting = SidebarWorkspace(id: waitingUnread, title: "Permission prompt", agentWorking: false,
                                       kind: .terminal, unread: .dot, activity: .waiting(kind: .permission))
        var programError = SidebarWorkspace(id: programErrorUnread, title: "OSC 7501 error", agentWorking: false,
                                            kind: .terminal, unread: .dot, activity: .error)
        programError.activityFromProgram = true
        var programWaiting = SidebarWorkspace(id: programWaitingUnread, title: "OSC 7501 waiting", agentWorking: false,
                                              kind: .terminal, unread: .dot, activity: .waiting(kind: .question))
        programWaiting.activityFromProgram = true

        let open = SidebarGroup(id: openGroup, name: "Open group", color: .red, isCollapsed: false,
                                workspaces: [program, plain, working])
        let collapsedBusyUnread = SidebarGroup(id: collapsedBusyUnreadGroup, name: "Collapsed busy+unread",
                                               color: .purple, isCollapsed: true, workspaces: [plain, working])
        let collapsedWorking = SidebarGroup(id: collapsedWorkingGroup, name: "Collapsed working",
                                            color: .blue, isCollapsed: true, workspaces: [working])
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let pinnedSection = LayoutSection(id: SidebarLayoutDocument.pinnedSectionID, region: .top, look: .builtIn, items: [
            LayoutItem(id: pinnedBusyUnread, ref: .workspace("up-pin-1")),
            LayoutItem(id: pinnedDirectBusyUnread, ref: .workspace("up-pin-2")),
            LayoutItem(id: pinnedWorkingOnly, ref: .workspace("up-pin-3")),
        ])
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: pinnedSection.id.rawValue)), nodes: []),
            SidebarSection(kind: .machine(machine), nodes: [
                .workspace(idle), .workspace(unread), .workspace(busy), .workspace(busyProg),
                .group(open), .group(collapsedBusyUnread), .group(collapsedWorking),
                .workspace(errored), .workspace(waiting), .workspace(programError), .workspace(programWaiting),
            ]),
        ])
        model.rowBadgeStyle = style
        model.layout = SidebarLayoutDocument(sections: [pinnedSection])
        model.docDrag = SidebarDocDrag(item: { _ in nil }, section: { _ in nil }, begin: { _ in [:] }, drop: { _, _ in }, adoptRef: { _ in nil })

        var pinMapped = SidebarItemInfo(title: "Pinned working + unread", symbol: "terminal")
        (pinMapped.unreadDot, pinMapped.activity) = SidebarMapping.bandMark(unread: true, activity: .working)
        var pinDirect = SidebarItemInfo(title: "Pinned direct both", symbol: "terminal")
        pinDirect.unreadDot = true
        pinDirect.activity = .working
        var pinWork = SidebarItemInfo(title: "Pinned working only", symbol: "terminal")
        (pinWork.unreadDot, pinWork.activity) = SidebarMapping.bandMark(unread: false, activity: .working)
        model.itemInfo = [
            pinnedBusyUnread: pinMapped,
            pinnedDirectBusyUnread: pinDirect,
            pinnedWorkingOnly: pinWork,
        ]

        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        sidebar.list.rowViews.values.forEach { $0.layoutSubtreeIfNeeded() }
        return sidebar
    }

    private static func badge(_ sidebar: SidebarView, _ id: WorkspaceID) throws -> RowBadgeView {
        try #require(sidebar.list.rowViews[.workspace(id)] as? WorkspaceRowView).rowBadge
    }

    private static func pinnedRow(_ sidebar: SidebarView, _ id: LayoutItemID) throws -> SidebarItemRowView {
        let block = try #require(sidebar.list.rowViews[.block(SidebarLayoutDocument.pinnedSectionID.rawValue)] as? SidebarBlockRowView)
        return try #require(block.region.itemViews[id])
    }

    private static func groupIndicator(_ sidebar: SidebarView, _ id: GroupID) throws -> StatusIndicatorView {
        let header = try #require(sidebar.list.rowViews[.group(id)] as? GroupHeaderRowView)
        func find(_ view: NSView) -> StatusIndicatorView? {
            if let indicator = view as? StatusIndicatorView { return indicator }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        return try #require(find(header))
    }

    @Test func unreadTakesPriorityOverWorkingWithoutCombinedSpinnerOverlay() throws {
        // Pin Reduce Motion off so `.success` uses the blue dot tint rather than the static check look.
        let savedReduceMotion = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = savedReduceMotion }

        let sidebar = Self.makeSidebar()

        let idle = try Self.badge(sidebar, Self.idleRow)
        #expect(idle.states.isEmpty && idle.isHidden)

        let unread = try Self.badge(sidebar, Self.unreadOnly)
        #expect(unread.states == [.success])
        #expect(unread.look == .plain && !unread.drawsBackdrop)

        // Working-only keeps its spinner.
        let working = try Self.badge(sidebar, Self.workingOnly)
        #expect(working.states == [.working])
        #expect(working.look == .plain && !working.drawsBackdrop)

        let busy = try Self.badge(sidebar, Self.busyOnly)
        #expect(busy.states == [.busy(progress: 0.5)])
        #expect(busy.look == .plain && !busy.drawsBackdrop)

        // Unread + working (plain, OSC 7501, and busy+progress): ONLY the unread blue dot.
        for id in [Self.plainBusyUnread, Self.programBusyUnread, Self.busyProgressUnread] {
            let badge = try Self.badge(sidebar, id)
            #expect(badge.states == [.success], "\(id): unread must take priority over working spinner")
            #expect(badge.look == .plain && !badge.drawsBackdrop)
            let indicators = badge.subviews.compactMap { $0 as? StatusIndicatorView }.filter { !$0.isHidden }
            #expect(indicators.count == 1)
            #expect(indicators.first?.state == .success)
            #expect(indicators.first?.indicator.plan.tint == .unread)
        }

        // Higher-priority states still outrank unread and working (plain and OSC 7501).
        #expect(try Self.badge(sidebar, Self.errorUnread).states == [.error])
        #expect(try Self.badge(sidebar, Self.waitingUnread).states == [.waiting])
        #expect(try Self.badge(sidebar, Self.programErrorUnread).states == [.error])
        #expect(try Self.badge(sidebar, Self.programWaitingUnread).states == [.waiting(kind: .question)])

        // Group headers: unread takes priority on both open and collapsed groups; working-only collapsed keeps spinner.
        #expect(try Self.groupIndicator(sidebar, Self.openGroup).state == .success)
        #expect(try Self.groupIndicator(sidebar, Self.collapsedBusyUnreadGroup).state == .success)
        #expect(try Self.groupIndicator(sidebar, Self.collapsedWorkingGroup).state == .working)

        // Pinned band rows: unread takes priority over working; working-only keeps spinner.
        let mappedPin = try Self.pinnedRow(sidebar, Self.pinnedBusyUnread)
        #expect(mappedPin.rowBadge.states == [.success] && !mappedPin.rowBadge.isHidden)
        #expect(mappedPin.activity.state == .idle)

        let directPin = try Self.pinnedRow(sidebar, Self.pinnedDirectBusyUnread)
        #expect(directPin.rowBadge.states == [.success] && !directPin.rowBadge.isHidden)
        #expect(directPin.activity.state == .idle)

        let workPin = try Self.pinnedRow(sidebar, Self.pinnedWorkingOnly)
        #expect(workPin.rowBadge.states.isEmpty && workPin.rowBadge.isHidden)
        #expect(workPin.activity.state == .working)
    }

    @Test func stackModeStillPrioritizesUnreadOverWorkingByDefault() throws {
        let sidebar = Self.makeSidebar(style: .stack)
        #expect(try Self.badge(sidebar, Self.plainBusyUnread).states == [.success])
        #expect(try Self.badge(sidebar, Self.workingOnly).states == [.working])
    }

    @Test func bandMarkPrioritizesErrorAndWaitingThenUnreadThenWorking() {
        let workingUnread = SidebarMapping.bandMark(unread: true, activity: .working)
        #expect(workingUnread.dot == true && workingUnread.activity == .idle)

        let busyUnread = SidebarMapping.bandMark(unread: true, activity: .busy(progress: 0.5))
        #expect(busyUnread.dot == true && busyUnread.activity == .idle)

        let pausedUnread = SidebarMapping.bandMark(unread: true, activity: .paused(progress: nil))
        #expect(pausedUnread.dot == true && pausedUnread.activity == .idle)

        let workingOnly = SidebarMapping.bandMark(unread: false, activity: .working)
        #expect(workingOnly.dot == false && workingOnly.activity == .working)

        let errorUnread = SidebarMapping.bandMark(unread: true, activity: .error)
        #expect(errorUnread.dot == false && errorUnread.activity == .error)

        let waitingUnread = SidebarMapping.bandMark(unread: true, activity: .waiting)
        #expect(waitingUnread.dot == false && waitingUnread.activity == .waiting)

        let idle = SidebarMapping.bandMark(unread: false, activity: .idle)
        #expect(idle.dot == false && idle.activity == .idle)
    }
}
