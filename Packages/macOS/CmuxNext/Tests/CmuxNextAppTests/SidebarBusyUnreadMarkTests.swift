import AppKit
@testable import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Regression proof for working + unread sidebar rows and group headers (`SidebarBusyUnreadMark`):
/// an OSC 7501 working workspace (`activityFromProgram`) with unread output used to show only a plain
/// grey spinner while its group header rolled up a blue unread dot. Every mode keeps the unread cue
/// visible on the workspace row, pinned row, and collapsed group header alike, while error and
/// needs-you states continue to outrank both.
@MainActor @Suite(.serialized) struct SidebarBusyUnreadMarkTests {
    private static let programBusyUnread = WorkspaceID("bu-program")
    private static let plainBusyUnread = WorkspaceID("bu-plain")
    private static let workingOnly = WorkspaceID("bu-working")
    private static let errorUnread = WorkspaceID("bu-error")
    private static let waitingUnread = WorkspaceID("bu-waiting")
    private static let openGroup = GroupID("bu-open-group")
    private static let collapsedGroup = GroupID("bu-collapsed-group")
    private static let pinnedItem = LayoutItemID("bu-pinned-item")

    private static func withMark(_ mark: SidebarBusyUnreadMark, body: () throws -> Void) rethrows {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let key = SidebarBusyUnreadMark.tunable.key
        let saved = TunableStore.shared.override(key)
        #expect(TunableStore.shared.set(key, mark.tunableValue) == mark.tunableValue)
        SidebarTunablesWatch.shared.changed()
        defer {
            _ = TunableStore.shared.set(key, saved)
            SidebarTunablesWatch.shared.changed()
        }
        try body()
    }

    private static func makeSidebar() -> SidebarView {
        var program = SidebarWorkspace(id: programBusyUnread, title: "shadow looks bad", agentWorking: true,
                                       kind: .terminal, unread: .dot, activity: .working)
        program.activityFromProgram = true
        let plain = SidebarWorkspace(id: plainBusyUnread, title: "chat gui minimize iteration speed", agentWorking: true,
                                     kind: .terminal, unread: .count(2), activity: .working)
        let working = SidebarWorkspace(id: workingOnly, title: "background build", agentWorking: true,
                                       kind: .terminal, unread: .none, activity: .working)
        let errored = SidebarWorkspace(id: errorUnread, title: "failed deploy", agentWorking: false,
                                       kind: .terminal, unread: .dot, activity: .error)
        let waiting = SidebarWorkspace(id: waitingUnread, title: "permission prompt", agentWorking: false,
                                       kind: .terminal, unread: .dot, activity: .waiting(kind: .permission))

        let open = SidebarGroup(id: openGroup, name: "12/7/26 sessions", color: .red, isCollapsed: false,
                                workspaces: [program, plain, working])
        let collapsed = SidebarGroup(id: collapsedGroup, name: "Collapsed", color: .purple, isCollapsed: true,
                                     workspaces: [plain, working])
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let pinnedSection = LayoutSection(id: SidebarLayoutDocument.pinnedSectionID, region: .top, look: .builtIn, items: [
            LayoutItem(id: pinnedItem, ref: .workspace("bu-pinned")),
        ])
        let model = SidebarModel(sections: [
            SidebarSection(kind: .custom(SidebarCustomSection(id: pinnedSection.id.rawValue)), nodes: []),
            SidebarSection(kind: .machine(machine), nodes: [
                .group(open), .group(collapsed), .workspace(errored), .workspace(waiting),
            ]),
        ])
        model.layout = SidebarLayoutDocument(sections: [pinnedSection])
        model.docDrag = SidebarDocDrag(item: { _ in nil }, section: { _ in nil }, begin: { _ in [:] }, drop: { _, _ in }, adoptRef: { _ in nil })
        var pinInfo = SidebarItemInfo(title: "Pinned working + unread", symbol: "terminal")
        (pinInfo.unreadDot, pinInfo.activity) = SidebarMapping.bandMark(unread: true, activity: .working)
        model.itemInfo = [pinnedItem: pinInfo]
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        sidebar.list.rowViews.values.forEach { $0.layoutSubtreeIfNeeded() }
        return sidebar
    }

    private static func badge(_ sidebar: SidebarView, _ id: WorkspaceID) throws -> RowBadgeView {
        try #require(sidebar.list.rowViews[.workspace(id)] as? WorkspaceRowView).rowBadge
    }

    private static func pinnedRow(_ sidebar: SidebarView) throws -> SidebarItemRowView {
        let block = try #require(sidebar.list.rowViews[.block(SidebarLayoutDocument.pinnedSectionID.rawValue)] as? SidebarBlockRowView)
        return try #require(block.region.itemViews[pinnedItem])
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

    @Test(arguments: SidebarBusyUnreadMark.allCases)
    func workingAndUnreadRowsAndCollapsedGroupsFollowConfiguredMark(_ mark: SidebarBusyUnreadMark) throws {
        try Self.withMark(mark) {
            let sidebar = Self.makeSidebar()
            for id in [Self.programBusyUnread, Self.plainBusyUnread] {
                let badge = try Self.badge(sidebar, id)
                switch mark {
                case .dotInSpinner:
                    #expect(badge.states == [.working], "\(id): expected spinner state")
                    #expect(badge.look == .plain && !badge.drawsBackdrop)
                    #expect(badge.unreadOverlay == .centerDot, "\(id): expected blue dot inside spinner")
                case .blueDot:
                    #expect(badge.states == [.success], "\(id): expected blue dot overriding spinner")
                    #expect(badge.look == .plain && !badge.drawsBackdrop)
                    #expect(badge.unreadOverlay == .none)
                case .blueSpinner:
                    #expect(badge.states == [.working])
                    #expect(badge.look == .plain && !badge.drawsBackdrop)
                    #expect(badge.unreadOverlay == .tintSpinner)
                case .sideBySide:
                    #expect(badge.states == [.working, .success])
                    #expect(badge.look == .pair && !badge.drawsBackdrop)
                    #expect(badge.unreadOverlay == .none)
                }
            }

            let working = try Self.badge(sidebar, Self.workingOnly)
            #expect(working.states == [.working] && working.unreadOverlay == .none)

            let errored = try Self.badge(sidebar, Self.errorUnread)
            #expect(errored.states == [.error] && errored.unreadOverlay == .none)
            let waiting = try Self.badge(sidebar, Self.waitingUnread)
            #expect(waiting.states == [.waiting] && waiting.unreadOverlay == .none)

            let openIndicator = try Self.groupIndicator(sidebar, Self.openGroup)
            #expect(openIndicator.state == .success && openIndicator.unreadOverlay == .none)

            let collapsedIndicator = try Self.groupIndicator(sidebar, Self.collapsedGroup)
            switch mark {
            case .dotInSpinner, .sideBySide:
                #expect(collapsedIndicator.state == .working && collapsedIndicator.unreadOverlay == .centerDot)
            case .blueDot:
                #expect(collapsedIndicator.state == .success && collapsedIndicator.unreadOverlay == .none)
            case .blueSpinner:
                #expect(collapsedIndicator.state == .working && collapsedIndicator.unreadOverlay == .tintSpinner)
            }
        }
    }

    @Test func defaultReplacesSpinnerWithBlueDot() throws {
        #expect(SidebarBusyUnreadMark.tunable.defaultValue == .blueDot)
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let key = SidebarBusyUnreadMark.tunable.key
        let saved = TunableStore.shared.override(key)
        _ = TunableStore.shared.set(key, nil)
        SidebarTunablesWatch.shared.changed()
        defer {
            _ = TunableStore.shared.set(key, saved)
            SidebarTunablesWatch.shared.changed()
        }
        let sidebar = Self.makeSidebar()
        #expect(try Self.badge(sidebar, Self.programBusyUnread).states == [.success])
        #expect(try Self.badge(sidebar, Self.programBusyUnread).unreadOverlay == .none)
        #expect(try Self.groupIndicator(sidebar, Self.collapsedGroup).state == .success)
        #expect(try Self.groupIndicator(sidebar, Self.collapsedGroup).unreadOverlay == .none)
        #expect(try Self.pinnedRow(sidebar).rowBadge.states == [.success])
        #expect(try Self.pinnedRow(sidebar).rowBadge.unreadOverlay == .none)
        #expect(try Self.pinnedRow(sidebar).activity.state == .idle)
    }

    @Test func liveTunableToggleUpdatesRenderedRowsGroupsAndPinnedItems() throws {
        // The closure says that it throws: each `try` in it is an argument of an expectation macro, and a closure's
        // effects are worked out before a macro expands, so without the signature it is taken as one that cannot throw.
        try Self.withMark(.dotInSpinner) { () throws -> Void in
            let sidebar = Self.makeSidebar()
            let observed1 = try Self.badge(sidebar, Self.programBusyUnread).unreadOverlay
            #expect(observed1 == .centerDot)
            let observed2 = try Self.groupIndicator(sidebar, Self.collapsedGroup).unreadOverlay
            #expect(observed2 == .centerDot)
            let observed3 = try Self.pinnedRow(sidebar).rowBadge.unreadOverlay
            #expect(observed3 == .centerDot)

            let key = SidebarBusyUnreadMark.tunable.key
            #expect(TunableStore.shared.set(key, SidebarBusyUnreadMark.blueDot.tunableValue) == SidebarBusyUnreadMark.blueDot.tunableValue)
            SidebarTunablesWatch.shared.changed()
            sidebar.renderNow()
            sidebar.layoutSubtreeIfNeeded()

            let observed4 = try Self.badge(sidebar, Self.programBusyUnread).states
            #expect(observed4 == [.success])
            let observed5 = try Self.badge(sidebar, Self.programBusyUnread).unreadOverlay
            #expect(observed5 == .none)
            let observed6 = try Self.groupIndicator(sidebar, Self.collapsedGroup).state
            #expect(observed6 == .success)
            let observed7 = try Self.groupIndicator(sidebar, Self.collapsedGroup).unreadOverlay
            #expect(observed7 == .none)
            let observed8 = try Self.pinnedRow(sidebar).rowBadge.states
            #expect(observed8 == [.success])
            let observed9 = try Self.pinnedRow(sidebar).rowBadge.unreadOverlay
            #expect(observed9 == .none)
        }
    }

    @Test func pausedUnreadPinnedRowDrawsOneDotNeverTwo() {
        let pair = SidebarMapping.bandMark(unread: true, activity: .paused(progress: nil))
        #expect(pair.dot == true && pair.activity == .idle)
    }

    @Test func centerDotOverlayCentersSymmetricallyAndFallsBackOnNonRingGlyphs() {
        for scale: CGFloat in [1, 2] {
            let layer = StatusIndicatorLayer()
            layer.contentsScale = scale
            layer.frame = CGRect(x: 0, y: 0, width: 12, height: 12)
            layer.colors = .status(loading: nil)
            let arcPlan = StatusIndicatorPlan.make(.working, style: .arc, animates: true, set: .codex)
            layer.apply(arcPlan, config: StatusIndicatorConfig())
            layer.unreadOverlay = .centerDot
            let dot = layer.centerDotLayer
            #expect(dot != nil)
            if let dot {
                let leftGap = dot.frame.minX
                let rightGap = 12 - dot.frame.maxX
                #expect(abs(leftGap - rightGap) < 0.001, "scale \(scale): asymmetric \(leftGap) vs \(rightGap)")
            }
        }

        // Resizing from .zero to 12x12 must refresh glyph stroke color from blue fallback back to neutral spinner ink,
        // and shrinking below the 5 pt inner-hole threshold must fall back cleanly to blue tint.
        let resizeLayer = StatusIndicatorLayer()
        resizeLayer.contentsScale = 2
        let resizeColors = StatusIndicatorLayer.Colors.status(loading: nil)
        resizeLayer.colors = resizeColors
        let resizePlan = StatusIndicatorPlan.make(.working, style: .arc, animates: true, set: .codex)
        resizeLayer.apply(resizePlan, config: StatusIndicatorConfig())
        resizeLayer.unreadOverlay = .centerDot
        #expect(resizeLayer.centerDotLayer == nil && resizeLayer.tintsGlyphUnread)
        resizeLayer.frame = CGRect(x: 0, y: 0, width: 12, height: 12)
        #expect(resizeLayer.centerDotLayer != nil && !resizeLayer.tintsGlyphUnread)
        #expect(resizeLayer.glyphLayer?.strokeColor == resizeColors.color(for: resizePlan.tint))
        resizeLayer.frame = CGRect(x: 0, y: 0, width: 4, height: 4)
        #expect(resizeLayer.centerDotLayer == nil && resizeLayer.tintsGlyphUnread)
        #expect(resizeLayer.glyphLayer?.strokeColor == resizeColors.color(for: .unread))

        // Braille has no hollow center: falls back to blue tint with no overlapping center dot.
        let brailleLayer = StatusIndicatorLayer()
        brailleLayer.contentsScale = 2
        brailleLayer.frame = CGRect(x: 0, y: 0, width: 12, height: 12)
        brailleLayer.colors = .status(loading: nil)
        brailleLayer.apply(StatusIndicatorPlan(glyph: .braille, animation: .frames, tint: .spinner), config: StatusIndicatorConfig())
        brailleLayer.unreadOverlay = .centerDot
        #expect(brailleLayer.centerDotLayer == nil)
        #expect(brailleLayer.tintsGlyphUnread)
    }
}
