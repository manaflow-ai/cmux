import AppKit
import CmuxNextBridge
@testable import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// #27700 / single unpin button: a pinned group header whose leading pin is shown uses that pin as its own Unpin
/// (`SidebarPinToggle` — hovering the left pin previews unpin, clicking it unpins without folding) and hides the
/// duplicate trailing Unpin button beside `+` and `⋮`. When a pinned group draws no leading pin (Debug `ownIcon`
/// look with its own icon), the trailing hover Unpin button stays as its fallback; an unpinned header shows none.
@MainActor @Suite(.serialized, .closesItsWindows) struct GroupHeaderUnpinButtonTests {
    final class Harness {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        let sidebar: SidebarView
        let id = GroupID("grp-unpin")
        private(set) var items: [(GroupID, String)] = []
        private(set) var intents: [SidebarIntent] = []

        init(pinned: Bool, icon: WorkspaceIcon? = nil) throws {
            let store = DaemonStore()
            store.apply(snapshot: DaemonTree(workspaces: [
                WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: nil, resourceID: ResourceID(rawValue: "ws-0"), name: "w0"),
            ]))
            let section = try #require(SidebarMapping.shared.sections(store.sidebarSections,
                                                                       machine: SidebarMachine(id: .local, name: "This Mac", kind: .local)).first)
            var group = SidebarGroup(id: id, name: "Chief agents", color: .blue, isPinned: pinned, workspaces: section.workspaces)
            group.icon = icon
            sidebar = SidebarView(model: SidebarModel(sections: [CmuxNextSidebar.SidebarSection(kind: section.kind, nodes: [.group(group)])]),
                                  design: DesignSettings())
            sidebar.frame = NSRect(x: 0, y: 0, width: 280, height: 600)
            sidebar.list.onGroupEditorItem = { [unowned self] group, item in items.append((group, item)) }
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(sidebar)
            sidebar.list.reload(animated: false)
            sidebar.layoutSubtreeIfNeeded()
            sidebar.list.model.onIntent = { [unowned self] intent in intents.append(intent) }
        }

        /// The header, wired and hovered (its actions show).
        func hoveredHeader() throws -> GroupHeaderRowView {
            let header = try #require(sidebar.list.rowViews[.group(id)] as? GroupHeaderRowView)
            sidebar.list.wire(header, key: .group(id))
            header.isHovered = true
            header.needsLayout = true
            header.layoutSubtreeIfNeeded()
            return header
        }

        /// A click on `button` as the window routes it: the row's hit test picks the view, then its own action
        /// runs (not performClick, which spins a nested event loop on macOS 27, `GroupPaletteDefaultTests`).
        func click(_ button: NSButton, in header: GroupHeaderRowView) throws {
            let center = header.convert(NSPoint(x: button.frame.midX, y: button.frame.midY), to: header.superview)
            try #require(header.hitTest(center) === button, "the click at the button's center does not reach it")
            #expect(button.sendAction(button.action, to: button.target), "the button has no action")
        }

        var toggles: Int {
            intents.filter { if case .toggleCollapse(.group(id)) = $0 { true } else { false } }.count
        }
    }

    @Test func aClickOnAPinnedHeadersUnpinButtonUnpinsAndDoesNotFold() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let harness = try Harness(pinned: true)
        defer { harness.window.close() }
        let header = try harness.hoveredHeader()
        #expect(header.pinSquareFrame != nil, "the pinned header draws no leading pin")
        let toggle = try #require(header.pinToggle, "the leading pin is not wired as Unpin")
        #expect(!toggle.button.isHidden, "the leading pin's Unpin button is hidden")
        #expect(toggle.button.accessibilityLabel() == GroupEditorStrings.unpin)
        #expect(header.pinButton.isHidden || header.pinButton.alphaValue == 0,
                "a hovered pinned header with a leading pin showed a second trailing Unpin button")
        #expect(!header.addButton.isHidden && header.addButton.alphaValue > 0, "the + still shows on hover")
        #expect(!header.moreButton.isHidden && header.moreButton.alphaValue > 0, "the ⋮ still shows on hover")
        let pinCenter = toggle.button.convert(NSPoint(x: toggle.button.bounds.midX, y: toggle.button.bounds.midY), to: nil)
        PointerHover.setDebugPointer(pinCenter, in: harness.window)
        defer { PointerHover.setDebugPointer(nil, in: harness.window) }
        toggle.button.layoutSubtreeIfNeeded()
        #expect(toggle.isPreviewing, "hovering the left pin did not preview unpin")
        #expect(header.pin.alphaValue < 0.01, "the resting pin stayed visible under the unpin preview")
        #expect(toggle.button.image?.representations.isEmpty == false, "the left pin hover preview drew no unpin glyph")
        try harness.click(toggle.button, in: header)
        #expect(harness.items.map(\.1) == ["workspaceGroup.togglePin"], "\(harness.items)")
        #expect(harness.items.first?.0 == harness.id)
        #expect(harness.toggles == 0, "the Unpin click folded the group: \(harness.intents)")
    }

    /// A pinned group header that draws no leading pin (`pinnedRowLeadsWithOwnIcon` with its own icon) keeps the
    /// trailing hover Unpin button left of `+` so the group still has a single way to unpin from its header;
    /// switching back to `pinThenIcon` clears that trailing button and activates the left pin toggle instead.
    @Test func aPinnedHeaderWithNoLeadingPinKeepsItsTrailingUnpinButton() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let key = SidebarPinnedRowLeading.tunable.key
        let previous = TunableStore.shared.override(key)
        defer { TunableStore.shared.set(key, previous) }
        try #require(TunableStore.shared.set(key, SidebarPinnedRowLeading.ownIcon.tunableValue) == SidebarPinnedRowLeading.ownIcon.tunableValue)
        let harness = try Harness(pinned: true, icon: .page(.folder))
        defer { harness.window.close() }
        let header = try harness.hoveredHeader()
        #expect(header.pinSquareFrame == nil, "the header unexpectedly drew a leading pin in ownIcon mode")
        #expect(header.pinToggle?.button.isHidden != false, "the leading pin toggle stayed visible without a leading pin")
        let pin = header.pinButton
        #expect(!pin.isHidden && pin.alphaValue > 0, "a pinned header with no leading pin shows no fallback Unpin button")
        #expect(pin.accessibilityLabel() == GroupEditorStrings.unpin)
        for other in [header.addButton, header.moreButton] {
            #expect(!pin.frame.intersects(other.frame), "the Unpin button overlaps \(other)")
        }
        #expect(pin.frame.maxX <= header.addButton.frame.minX, "the Unpin button sits left of the +")
        try harness.click(pin, in: header)
        #expect(harness.items.map(\.1) == ["workspaceGroup.togglePin"], "\(harness.items)")
        #expect(harness.items.first?.0 == harness.id)
        #expect(harness.toggles == 0, "the Unpin click folded the group: \(harness.intents)")

        // Switching back to leading-pin mode on the same hovered header clears the trailing Unpin and activates the left pin.
        try #require(TunableStore.shared.set(key, SidebarPinnedRowLeading.pinThenIcon.tunableValue) == SidebarPinnedRowLeading.pinThenIcon.tunableValue)
        header.needsLayout = true
        header.layoutSubtreeIfNeeded()
        #expect(header.pinSquareFrame != nil, "switching back to pinThenIcon did not restore the leading pin")
        #expect(header.pinToggle?.button.isHidden == false, "switching back to pinThenIcon did not activate the leading pin toggle")
        #expect(pin.isHidden || pin.alphaValue == 0, "trailing Unpin stayed visible after leading pin returned")
        let center = header.convert(NSPoint(x: pin.frame.midX, y: pin.frame.midY), to: header.superview)
        #expect(header.hitTest(center) == nil, "cleared trailing Unpin still took a click")
        let axChildren = header.accessibilityChildren() ?? []
        #expect(!axChildren.contains { (($0 as? NSView) ?? ($0 as? NSCell)?.controlView) === pin },
                "cleared trailing Unpin stayed in the accessibility tree")
    }

    /// The leading pin toggle takes the left pin's own ink in every header paint style (including `chip`, where
    /// the left pin sits on the colored chip while the trailing buttons sit off the chip in quiet ink).
    @Test func leadingPinToggleMatchesPinInkAcrossHeaderStyles() throws {
        let harness = try Harness(pinned: true)
        defer { harness.window.close() }
        let header = try harness.hoveredHeader()
        let toggle = try #require(header.pinToggle, "the leading pin is not wired as Unpin")
        let row = SidebarRow(key: .group(harness.id), y: 0, height: 24, section: .pinned, group: harness.id,
                             siblingIndex: 0, parentIndex: nil, isLastInGroup: false, isCollapsed: false,
                             childCount: 1, groupColor: nil)
        let group = SidebarGroup(id: harness.id, name: "Chief agents", color: .blue, isPinned: true, workspaces: [])
        for style: SidebarGroupBackgroundStyle in [.solid, .glass, .sections, .folder, .chip] {
            var details = GroupHeaderDetails()
            details.background = style
            header.configure(group, row: row, details: details, animated: false)
            header.layoutSubtreeIfNeeded()
            header.updateLayer()
            #expect(toggle.button.tintOverride == header.pin.contentTintColor,
                    "\(style): leading pin toggle tint \(String(describing: toggle.button.tintOverride)) != pin tint \(String(describing: header.pin.contentTintColor))")
        }
    }

    /// The editor's Pin row was titled when it opened: an Unpin from the header closes it, so that row
    /// cannot read Unpin Group and pin the group again.
    @Test(.enabled("the editor bubble is a window on screen") { await GroupPaletteDefaultTests.hasDisplay() })
    func unpinningFromTheHeaderClosesAnOpenGroupEditor() throws {
        let harness = try Harness(pinned: true)
        defer { SidebarMenuAnchorTests.close(harness.sidebar, harness.window) } // the editor's bubble is a window too
        harness.window.orderFrontRegardless() // the editor's bubble opens from a window on a screen
        harness.sidebar.list.groupEditing.open(harness.id, from: .moreButton)
        try #require(harness.sidebar.list.groupEditor.isVisible)
        let header = try harness.hoveredHeader()
        let toggle = try #require(header.pinToggle, "the leading pin is not wired as Unpin")
        try harness.click(toggle.button, in: header)
        #expect(!harness.sidebar.list.groupEditor.isVisible, "the editor stayed open with a stale Unpin Group row")
        #expect(harness.items.map(\.1) == ["workspaceGroup.togglePin"], "\(harness.items)")
    }

    @Test func aPinnedHeaderAtRestShowsNoUnpinButton() throws {
        let harness = try Harness(pinned: true)
        defer { harness.window.close() }
        let header = try harness.hoveredHeader()
        header.isHovered = false
        header.needsLayout = true
        header.layoutSubtreeIfNeeded()
        #expect(header.pinButton.isHidden || header.pinButton.alphaValue == 0)
        #expect(header.pinToggle?.isPreviewing != true, "the leading pin previewed unpin at rest")
    }

    @Test func anUnpinnedHeaderShowsNoPinButtonOnHover() throws {
        let harness = try Harness(pinned: false)
        defer { harness.window.close() }
        let header = try harness.hoveredHeader()
        #expect(header.pinButton.isHidden || header.pinButton.alphaValue == 0, "an unpinned header drew an empty pin")
        #expect(header.pinToggle?.button.isHidden != false, "an unpinned header showed a leading pin toggle")
        #expect(!header.addButton.isHidden, "the + still shows on hover")
    }
}
