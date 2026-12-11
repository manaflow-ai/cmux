import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Foundation
import Testing

/// https://github.com/manaflow-ai/cmux/issues/56146: a workspace pinned inside a sidebar group ("Cloud startup time to
/// first token" in the group "cmux next cloud") drew no pin at rest, so it looked unpinned. Pinned-ness was a property of
/// where a row draws (the Pinned band's leading pin), never of the workspace: a grouped row (`WorkspaceRowView`) had no pin
/// mark at all, and the band's rows lost theirs when they had a favicon (https://github.com/manaflow-ai/cmux/issues/42431,
/// `PinnedRowsShareHomeColumnTests`). The contract here: the document's in-group pin reaches the row
/// (`SidebarWorkspace.isPinnedInGroup`), survives a row patch and clears on unpin; and the row draws its pin at every
/// density, with or without its own icon or status; an unpinned sibling draws none.
///
/// The mark that fixed it was a small pin in the row's trailing cluster, with the title on the lead column, so a pinned
/// row read one way in the Pinned band and another inside a group. A member pinned in its group draws the band row's
/// pin (`WorkspaceRowLeadingPin`): the same glyph at the same size and ink in the lead column, its own icon and its
/// title one column in, the pin its own Unpin, and no pin in the trailing cluster, at rest or on hover.
@MainActor @Suite(.serialized, .closesItsWindows) struct GroupedPinnedRowShowsPinTests {
    static let session = "s-local"
    static let machine = "sec_m_s-local"

    static func ref(_ id: String) -> SidebarDocWorkspaceRef { SidebarDocWorkspaceRef(sessionID: session, workspaceID: id) }
    static func ws(_ id: String) -> SidebarWorkspace { SidebarWorkspace(id: WorkspaceID(id), title: id) }

    /// This Mac: group `gm` (`ws-1` pinned in it when `pinned`, `ws-2`), loose `ws-3` carrying a stale mark.
    static func projection(pinned: Bool) -> SidebarDocProjection {
        let records = SidebarDocRecords(sections: [
            machine: SidebarDocSection(id: machine, kind: .machine(session: session)),
        ], items: [
            "itm_gm": SidebarDocItem(id: "itm_gm", section: machine, body: .group(name: "cmux next cloud", color: nil, icon: nil, collapsed: false)),
            "itm_1": SidebarDocItem(id: "itm_1", section: machine, parent: "itm_gm", body: .workspace(ref("ws-1")), pinnedInGroup: pinned),
            "itm_2": SidebarDocItem(id: "itm_2", section: machine, parent: "itm_gm", body: .workspace(ref("ws-2"))),
            "itm_3": SidebarDocItem(id: "itm_3", section: machine, body: .workspace(ref("ws-3")), pinnedInGroup: true),
        ])
        let rows = [
            SidebarDocRow(key: "itm_gm", kind: "group", section: machine, item: "itm_gm"),
            SidebarDocRow(key: "itm_1", kind: "item", section: machine, parent: "itm_gm", depth: 1, item: "itm_1", ref: ref("ws-1")),
            SidebarDocRow(key: "itm_2", kind: "item", section: machine, parent: "itm_gm", depth: 1, item: "itm_2", ref: ref("ws-2")),
            SidebarDocRow(key: "itm_3", kind: "item", section: machine, item: "itm_3", ref: ref("ws-3")),
        ]
        return SidebarDocProjection(rows: rows, records: records, revision: 1)
    }

    static func raw() -> [SidebarSection] {
        [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [
            .group(SidebarGroup(id: GroupID("itm_gm"), name: "cmux next cloud", workspaces: [ws("ws-1"), ws("ws-2")])), .workspace(ws("ws-3")),
        ])]
    }

    static let drag = SidebarDocDrag(item: { key in
        if case let .workspace(id) = key { return "itm_" + id.rawValue.dropFirst(3) }
        return nil
    }, section: { id in id == .machine(.local) ? machine : nil }, begin: { _ in [:] }, drop: { _, _ in })

    /// Each row's pin mark, by workspace id.
    static func marks(_ sections: [SidebarSection]) -> [String: Bool] {
        var marks: [String: Bool] = [:]
        for node in sections.flatMap(\.nodes) {
            switch node {
            case .workspace(let workspace): marks[workspace.id.rawValue] = workspace.isPinnedInGroup
            case .group(let group): for workspace in group.workspaces { marks[workspace.id.rawValue] = workspace.isPinnedInGroup }
            case .item: break
            }
        }
        return marks
    }

    @Test func theDocumentsInGroupPinReachesTheRow() {
        let marks = Self.marks(Self.projection(pinned: true).arrange(Self.raw(), drag: Self.drag))
        #expect(marks["ws-1"] == true, "the member pinned in its group is not marked: \(marks)")
        #expect(marks["ws-2"] == false, "an unpinned sibling is marked: \(marks)")
        #expect(marks["ws-3"] == false, "a stale mark on a loose row is not a pin: \(marks)")
    }

    @Test func unpinClearsTheMarkOnAnArrangedList() {
        // A fold passes the shown list back in: the old mark must not stay.
        let once = Self.projection(pinned: true).arrange(Self.raw(), drag: Self.drag)
        let again = Self.projection(pinned: false).arrange(once, drag: Self.drag)
        #expect(Self.marks(again).values.allSatisfy { !$0 }, "\(Self.marks(again))")
    }

    @Test func aRowPatchKeepsThePinMark() {
        // A title or status tick patches the row in place, with no `arrange`: the mark must stay.
        let model = SidebarModel(sections: Self.projection(pinned: true).arrange(Self.raw(), drag: Self.drag))
        var renamed = Self.ws("ws-1")
        renamed.title = "Cloud startup time to first token"
        renamed.activity = .working(progress: nil)
        #expect(model.patchWorkspaces([renamed]))
        #expect(Self.marks(model.sections)["ws-1"] == true)
    }

    // MARK: - The row draws it

    static let pinnedID = WorkspaceID("pin-mark-pinned"), iconID = WorkspaceID("pin-mark-icon"), siblingID = WorkspaceID("pin-mark-sibling")
    /// Pinned in its group, its favicon its shown tab's, not the workspace's own.
    static let tabID = WorkspaceID("pin-mark-tab")
    /// A text-only workspace pinned in the Pinned band (``Listed``).
    static let band = LayoutItem(id: LayoutItemID("itm_pin_mark_band"), ref: .workspace("local:pin-mark-band"))

    /// A group's members: a pinned text-only row, a pinned row with a favicon and the working spinner, a pinned row whose
    /// favicon is its shown tab's, and an unpinned sibling with an icon.
    static func members() -> [SidebarWorkspace] {
        var pinned = SidebarWorkspace(id: pinnedID, title: "Cloud startup time to first token")
        pinned.isPinnedInGroup = true
        var icon = SidebarWorkspace(id: iconID, title: "Docs", icon: .favicon(PinnedSummaryDensityTests.favicon), activity: .working(progress: nil))
        icon.isPinnedInGroup = true
        // Agent work draws only on a row whose agent is working (the row rules turn `.working` to idle otherwise, as
        // `SidebarRowCornerBadgeTests` sets it): without this the row has no spinner to draw at all.
        icon.agentWorking = true
        var tab = SidebarWorkspace(id: tabID, title: "A page", icon: .favicon(PinnedSummaryDensityTests.favicon))
        tab.isPinnedInGroup = true
        tab.iconFromShownTab = true
        return [pinned, icon, tab, SidebarWorkspace(id: siblingID, title: "Unpinned sibling", icon: .emoji("🚀"))]
    }

    /// The group of ``members()`` in a sidebar `width` wide.
    static func sidebar(width: CGFloat) -> (SidebarView, NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: [
            .group(SidebarGroup(id: GroupID("g-pin-mark"), name: "cmux next cloud", workspaces: members())),
        ])], activeWorkspaceID: siblingID)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: width, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        sidebar.layoutSubtreeIfNeeded()
        sidebar.renderNow()
        sidebar.list.reload(animated: false)
        sidebar.layoutSubtreeIfNeeded()
        return (sidebar, window)
    }

    static func row(_ sidebar: SidebarView, _ id: WorkspaceID) throws -> WorkspaceRowView {
        let row = try #require(sidebar.list.rowViews[.workspace(id)] as? WorkspaceRowView, "no row for \(id.rawValue)")
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        return row
    }

    /// The marks `row` draws now beside its leading pin, its agent mark, its muted mark and its signature: a pin in the
    /// trailing cluster would be one.
    static func otherMarks(_ row: WorkspaceRowView) -> [NSView] {
        let known: [NSView?] = [row.leadingPin.mark, row.agentMark, row.mutedMark, row.signatureMark]
        return row.subviews.filter { view in view is DecorativeImageView && !view.isHidden && !known.contains { $0 === view } }
    }

    /// Where `row` draws its working status, in the row's coordinates: the last glyph of its badge under the shipped
    /// badge styles (the badge draws the status then, and the status glyph stays idle with no frame of its own), else
    /// the status glyph (the `trailing` style). nil when neither draws.
    static func statusMark(_ row: WorkspaceRowView) -> CGRect? {
        if !row.rowBadge.isHidden, row.rowBadge.alphaValue > 0 {
            row.rowBadge.layoutSubtreeIfNeeded()
            if let glyph = row.rowBadge.glyphFrames.last, glyph.width > 0 { return row.rowBadge.convert(glyph, to: row) }
        }
        guard !row.activity.isHidden, row.activity.alphaValue > 0, row.activity.frame.width > 0 else { return nil }
        return row.activity.frame
    }

    /// A member pinned in its group leads with its pin and draws none in its trailing cluster: the pin's ink sits in
    /// the lead column before the title, a text-only row's title takes the text column, a row with its own icon keeps
    /// it and its status one icon column in, a shown tab's favicon gives way to the pin, and the unpinned sibling keeps
    /// its place. nil is the narrowest sidebar (``Metrics/sidebarMinWidth``, main-actor, so read in the body).
    @Test(arguments: DensityPreset.allCases, [nil, 260] as [CGFloat?])
    func aPinnedGroupMemberLeadsWithItsPinAndDrawsNoTrailingPin(_ preset: DensityPreset, width: CGFloat?) throws {
        let width = width ?? Metrics.sidebarMinWidth
        try autoreleasepool {
            Motion.reduceMotionOverride = true
            defer { Motion.reduceMotionOverride = nil }
            try DensityTokens.$scoped.withValue(preset.tokens) {
                let (sidebar, window) = Self.sidebar(width: width)
                defer { window.close() }
                let what = "\(preset.rawValue)/\(Int(width))pt"
                let sibling = try Self.row(sidebar, Self.siblingID)
                let columns = SidebarStyle.columns(rowWidth: sibling.bounds.width, depth: sibling.treeDepth)
                for id in [Self.pinnedID, Self.iconID, Self.tabID] {
                    let row = try Self.row(sidebar, id)
                    let pin = row.leadingPin
                    #expect(!pin.mark.isHidden && pin.mark.image != nil && pin.mark.alphaValue > 0.5,
                            "\(what): \(id.rawValue), pinned in its group, draws no pin")
                    let ink = try #require(pin.inkFrame, "\(what): \(id.rawValue)'s pin has no ink")
                    #expect(row.bounds.contains(ink), "\(what): \(id.rawValue)'s pin is at \(ink), outside the row \(row.bounds)")
                    #expect(ink.minX >= columns.lead - 1 && ink.maxX <= columns.text + 0.5,
                            "\(what): \(id.rawValue)'s pin \(ink) is not in the lead column \(columns.lead)...\(columns.text)")
                    #expect(ink.maxX <= row.title.frame.minX + 0.5,
                            "\(what): \(id.rawValue)'s pin \(ink) does not sit before its title at \(row.title.frame.minX)")
                    #expect(pin.isItsOwnUnpin, "\(what): \(id.rawValue)'s pin is only a mark")
                    #expect(!SidebarHoverPinTests.shows(row.pinSlot.made), "\(what): \(id.rawValue) draws a hover pin at rest")
                    #expect(Self.otherMarks(row).isEmpty, "\(what): \(id.rawValue) draws a second mark: \(Self.otherMarks(row))")
                    #expect(row.accessibilityLabel()?.contains(CmuxNextSidebar.Strings.pinned) == true,
                            "\(what): \(id.rawValue)'s label does not say Pinned: \(row.accessibilityLabel() ?? "")")
                }
                // The text-only row's title takes the text column, where an icon row's title starts.
                let pinned = try Self.row(sidebar, Self.pinnedID)
                #expect(pinned.icon.isHidden || pinned.icon.frame.width == 0, "\(what): the text-only pinned row draws an icon")
                #expect(abs(pinned.title.frame.minX - sibling.title.frame.minX) <= 0.5,
                        "\(what): the pinned title starts at \(pinned.title.frame.minX), an icon row's at \(sibling.title.frame.minX)")
                // A shown tab's favicon is not the workspace's icon: it gives way to the pin, and the row reads as text only.
                let tab = try Self.row(sidebar, Self.tabID)
                #expect(tab.icon.isHidden || tab.icon.frame.width == 0, "\(what): a shown tab's favicon draws beside the pin")
                #expect(abs(tab.title.frame.minX - pinned.title.frame.minX) <= 0.5,
                        "\(what): the title after a shown tab's favicon starts at \(tab.title.frame.minX), not \(pinned.title.frame.minX)")
                // The favicon row keeps its icon and its spinner: the icon one column in, where an icon row's title
                // starts, its title an icon row's spacing after it, and the pin meets neither.
                let icon = try Self.row(sidebar, Self.iconID)
                let iconInk = try #require(icon.leadingPin.inkFrame, "\(what): the favicon row's pin has no ink")
                #expect(!icon.icon.isHidden && icon.icon.frame.width > 0, "\(what): the pinned favicon row lost its favicon")
                #expect(iconInk.maxX <= icon.icon.frame.minX + 0.5, "\(what): the pin \(iconInk) draws over the favicon \(icon.icon.frame)")
                #expect(abs(icon.icon.frame.minX - columns.text) <= 0.5,
                        "\(what): the favicon starts at \(icon.icon.frame.minX), not one column in at \(columns.text)")
                #expect(abs((icon.title.frame.minX - icon.icon.frame.minX) - (sibling.title.frame.minX - sibling.icon.frame.minX)) <= 0.5,
                        "\(what): the title sits \(icon.title.frame.minX - icon.icon.frame.minX) after the favicon, not an icon row's spacing")
                // The spinner is read where the row draws it: its badge here, never the idle status glyph's empty frame.
                let spinner = try #require(Self.statusMark(icon), "\(what): the pinned row lost its status spinner")
                #expect(icon.bounds.intersects(spinner), "\(what): the spinner \(spinner) is outside the row \(icon.bounds)")
                #expect(iconInk.maxX < spinner.minX, "\(what): the pin \(iconInk) meets the spinner \(spinner)")
                // The unpinned sibling draws no pin and keeps its place: its icon on the lead column, its title on the text column.
                #expect(sibling.leadingPin.mark.isHidden && sibling.leadingPin.toggle == nil, "\(what): the unpinned sibling draws a pin")
                #expect(abs(sibling.icon.frame.minX - columns.lead) <= 0.5 && abs(sibling.title.frame.minX - columns.text) <= 0.5,
                        "\(what): the unpinned sibling moved: icon at \(sibling.icon.frame.minX), title at \(sibling.title.frame.minX)")
            }
        }
    }

    // MARK: - As a pinned row of the band

    /// The list as the sidebar document draws it: the top block (Home), the Pinned block with one text-only pinned
    /// workspace, then the group of ``members()`` in a machine list. Every Pin and Unpin the rows run is recorded.
    @MainActor final class Listed {
        let list: SidebarListView
        let window: NSWindow
        /// Every pin run in a named direction (`SidebarModel.workspaceSetPinned`).
        private(set) var named: [(WorkspaceID, Bool)] = []
        /// Every pin toggle (`SidebarModel.workspacePin`).
        private(set) var toggled: [WorkspaceID] = []

        /// `pinned`: the workspaces the App's pin predicate reads as pinned; nil reads the three pinned members so.
        init(pinned: Set<WorkspaceID>? = nil) {
            _ = NSApplication.shared
            let suite = GroupedPinnedRowShowsPinTests.self
            let pinned = pinned ?? [suite.pinnedID, suite.iconID, suite.tabID]
            let home = HomePinnedRowAlignmentTests.home, band = suite.band
            let top = LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, arrangement: .list, items: [home])
            let pins = SidebarLayoutDocument.pinnedSection(items: [band])
            var bandInfo = SidebarItemInfo(title: "Dependency bump", symbol: "textformat")
            bandInfo.textOnly = true
            bandInfo.workspace = WorkspaceID("pin-mark-band")
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            let model = SidebarModel(sections: [
                SidebarSection(kind: .custom(SidebarCustomSection(id: top.id.rawValue)), nodes: []),
                SidebarSection(kind: .custom(SidebarCustomSection(id: pins.id.rawValue)), nodes: []),
                SidebarSection(kind: .machine(machine), nodes: [
                    .group(SidebarGroup(id: GroupID("g-pin-mark"), name: "cmux next cloud", workspaces: suite.members())),
                ]),
            ], activeWorkspaceID: suite.siblingID)
            list = SidebarListView(model: model)
            var metrics = SidebarRegionMetrics.standard
            metrics.trailingTrim = SidebarStyle.rowTrailingTrim
            list.blocks = SidebarListBlocks(sections: [top.id.rawValue: top, pins.id.rawValue: pins],
                                            infos: [home.id: .fallback(for: home), band.id: bandInfo], collapsed: [],
                                            look: .quiet, metrics: metrics, drawsLines: false, appHeights: [:])
            window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
            window.contentView = root
            list.frame = root.bounds
            root.addSubview(list)
            // Set before the first rows are wired: a row with no menu shows no hover controls.
            model.workspacePin = (isPinned: { pinned.contains($0) }, toggle: { [unowned self] in toggled.append($0) })
            model.workspaceSetPinned = { [unowned self] id, to in named.append((id, to)) }
            list.contextMenuProvider = { _ in NSMenu() }
            list.leftButtonIsDown = { false }
            window.orderFrontRegardless()
            list.reload(animated: false)
            list.layoutSubtreeIfNeeded()
            list.rowViews.values.forEach { $0.layoutSubtreeIfNeeded() }
            for region in list.blockRegions { region.itemViews.values.forEach { $0.needsLayout = true; $0.layoutSubtreeIfNeeded(); $0.layout() } }
            // The pointer is outside the window: no row or pin is under it until a test puts it there.
            PointerHover.setDebugPointer(nil, in: window)
        }

        /// Workspace row `id`, hovered or not, wired, laid out and painted.
        func row(_ id: WorkspaceID, hovered: Bool = false) throws -> WorkspaceRowView {
            list.setHovered(hovered ? .workspace(id) : nil)
            let row = try #require(list.rowViews[.workspace(id)] as? WorkspaceRowView, "no row for \(id.rawValue)")
            row.wire(id, in: list)
            row.needsLayout = true
            row.layoutSubtreeIfNeeded()
            row.updateLayer()
            return row
        }
    }

    /// The user, 2026-12-09: "for consistency pin indicator inside a group needs to be the same way as outside of
    /// group". The pin of a member pinned in its group is the pin of a pinned workspace's row in the Pinned band: the
    /// same glyph at the same size on the same x, in the same ink and opacity, with the title on the same text column.
    @Test(arguments: SidebarDensity.allCases)
    func aPinnedGroupMemberDrawsThePinOfAPinnedBandRow(_ density: SidebarDensity) throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        try SidebarGroupRailAlignmentTests.with(density, .off) {
            let listed = Listed()
            defer { listed.window.close() }
            let list = listed.list
            let band = try HomePinnedRowAlignmentTests.item(list, Self.band.id), member = try listed.row(Self.pinnedID)
            band.updateLayer()
            let bandPin = try #require(band.pinSquareView as? NSImageView, "\(density): the band row's pin is no image view")
            let bandInk = list.convert(try #require(band.pinInkFrame, "\(density): the Pinned band's row draws no pin"), from: band)
            let memberInk = list.convert(try #require(member.leadingPin.inkFrame, "\(density): the pinned member draws no pin"), from: member)
            // Each pin snaps to the window's pixel grid on its own, and the band's column meets the rows' lead within a
            // device pixel (as `HomePinnedRowAlignmentTests` allows): two pixels at most between the two pins.
            let pixel = max(0.5, 1 / max(1, listed.window.backingScaleFactor))
            #expect(abs(bandInk.minX - memberInk.minX) <= 2 * pixel,
                    "\(density): the member's pin starts at \(memberInk.minX), the band row's at \(bandInk.minX)")
            #expect(abs(bandInk.width - memberInk.width) <= 0.1 && abs(bandInk.height - memberInk.height) <= 0.1,
                    "\(density): the member's pin draws \(memberInk.size), the band row's \(bandInk.size)")
            let mark = member.leadingPin.mark
            let (image, bandImage) = (mark.image?.size, bandPin.image?.size)
            #expect(image != nil && image == bandImage,
                    "\(density): the member's pin image is \(String(describing: image)), the band row's \(String(describing: bandImage))")
            let (tint, bandTint) = (mark.contentTintColor, bandPin.contentTintColor)
            #expect(tint != nil && tint == bandTint,
                    "\(density): the member's pin is tinted \(String(describing: tint)), the band row's \(String(describing: bandTint))")
            #expect(abs(mark.alphaValue - bandPin.alphaValue) < 0.01,
                    "\(density): the member's pin draws at \(mark.alphaValue), the band row's at \(bandPin.alphaValue)")
            let bandTitle = HomePinnedRowAlignmentTests.x(list, band.titleFrame.minX, in: band)
            let memberTitle = HomePinnedRowAlignmentTests.x(list, member.title.frame.minX, in: member)
            #expect(abs(bandTitle - memberTitle) <= HomePinnedRowAlignmentTests.tolerance,
                    "\(density): the member's title starts at \(memberTitle), the band row's at \(bandTitle)")
        }
    }

    /// The leading pin is the member's Unpin, as the band row's is (`PinIsItsOwnUnpinTests`): a press on the drawn pin
    /// reaches its toggle, which sits over the pin at a row control's size and unpins that workspace in the named
    /// direction, never the toggle that would pin a row the pin predicate reads unpinned. Without that hook it runs the
    /// toggle, and while the row is renamed the pin is only a mark.
    @Test func aPressOnAPinnedGroupMembersPinUnpinsIt() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let listed = Listed(pinned: [])
        defer { listed.window.close() }
        for id in [Self.pinnedID, Self.iconID] {
            let row = try listed.row(id)
            let toggle = try #require(row.leadingPin.toggle, "\(id.rawValue): its pin is only a mark")
            #expect(!toggle.button.isHidden && row.leadingPin.isItsOwnUnpin, "\(id.rawValue): the pin's toggle is hidden")
            let square = row.leadingPin.mark.frame
            let center = NSPoint(x: square.midX, y: square.midY)
            #expect(toggle.button.frame.contains(center), "\(id.rawValue): the toggle \(toggle.button.frame) misses the pin \(square)")
            #expect(toggle.button.frame.width >= SidebarStyle.controlSize - 0.5, "\(id.rawValue): the toggle is smaller than a row control")
            #expect(toggle.button.accessibilityIdentifier() == "cmux.sidebar.workspace.\(id.rawValue).leadingPin",
                    "\(id.rawValue): the pin's identifier is \(toggle.button.accessibilityIdentifier())")
            let hit = row.hitTest(row.convert(center, to: row.superview))
            #expect(hit === toggle.button, "\(id.rawValue): a press on the pin reaches \(String(describing: hit)), not its toggle")
            toggle.button.performClick(nil)
            #expect(listed.named.last?.0 == id && listed.named.last?.1 == false,
                    "\(id.rawValue): the pin's press ran \(listed.named), not Unpin of that workspace")
        }
        #expect(listed.toggled.isEmpty, "a pin ran the toggle (\(listed.toggled)), which pins a row the predicate reads unpinned")
        let row = try listed.row(Self.pinnedID)
        listed.list.model.workspaceSetPinned = nil
        row.leadingPin.toggle?.button.performClick(nil)
        #expect(listed.toggled == [Self.pinnedID], "with no named direction the pin ran \(listed.toggled), not the toggle")
        row.renaming = true
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        #expect(!row.leadingPin.mark.isHidden, "the renamed row lost its pin")
        #expect(!row.leadingPin.isItsOwnUnpin, "the renamed row's pin takes a press")
    }

    /// One pin per row, as a pinned row of the band (`SidebarTileOnePinTests`): the leading pin is a pinned member's
    /// Unpin, so its hover controls add no second one beside the ⋮, even once that control was made. The ⋮ and the
    /// close stay, and the leading pin keeps its place. An unpinned sibling has no leading pin and keeps its hover Pin.
    @Test func aHoveredPinnedGroupMemberShowsNoSecondUnpin() throws {
        Motion.reduceMotionOverride = true // the controls show at once instead of fading in from 0
        defer { Motion.reduceMotionOverride = nil }
        let listed = Listed()
        defer { listed.window.close() }
        for id in [Self.pinnedID, Self.iconID] {
            let rest = try #require(try listed.row(id).leadingPin.inkFrame, "\(id.rawValue): no pin at rest")
            let row = try listed.row(id, hovered: true)
            _ = row.pinButton // made, as on a row that showed its hover pin before it was pinned
            row.needsLayout = true
            row.layoutSubtreeIfNeeded()
            #expect(row.leadingPin.isItsOwnUnpin, "\(id.rawValue): the hovered row's leading pin is only a mark")
            #expect(!SidebarHoverPinTests.shows(row.pinSlot.made), "\(id.rawValue): a second Unpin shows beside the ⋮")
            #expect(SidebarHoverPinTests.buttons(labelled: CmuxNextSidebar.Strings.unpinWorkspace, in: row).isEmpty,
                    "\(id.rawValue): the hovered row draws an Unpin beside its leading pin")
            #expect(SidebarHoverPinTests.shows(row.moreButton), "\(id.rawValue): no ⋮ on the hovered row")
            #expect(SidebarHoverPinTests.shows(row.closeButton) == row.isClosable, "\(id.rawValue): the hovered row's close is not as its row says")
            #expect(row.leadingPin.inkFrame == rest && row.leadingPin.mark.alphaValue > 0.5,
                    "\(id.rawValue): the leading pin moved or cleared on hover: \(String(describing: row.leadingPin.inkFrame)), at rest \(rest)")
        }
        let sibling = try listed.row(Self.siblingID, hovered: true)
        #expect(SidebarHoverPinTests.shows(sibling.pinButton), "the unpinned sibling offers no Pin on hover")
        #expect(sibling.pinButton.label == CmuxNextSidebar.Strings.pinWorkspace, "the sibling's hover pin reads \(sibling.pinButton.label)")
        #expect(sibling.pinButton.accessibilityPerformPress(), "the sibling's hover pin did not press")
        #expect(listed.toggled == [Self.siblingID], "the sibling's hover pin ran \(listed.toggled), not Pin Workspace on it")
    }

    /// Under the pointer the member's pin previews Unpin as the band row's does: the drawn pin gives way to the toggle's
    /// struck-through glyph, a repaint during the preview does not put it back, and leaving restores it.
    @Test func hoveringAPinnedGroupMembersPinPreviewsUnpin() throws {
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let listed = Listed()
        defer { listed.window.close() }
        let row = try listed.row(Self.pinnedID)
        let toggle = try #require(row.leadingPin.toggle, "the member's pin is only a mark")
        let mark = row.leadingPin.mark, rest = mark.alphaValue
        #expect(!toggle.isPreviewing && rest > 0.5, "with no pointer on it the pin previews Unpin or is clear")
        PointerHover.setDebugPointer(PinIsItsOwnUnpinTests.middle(of: toggle.button), in: listed.window)
        defer { PointerHover.setDebugPointer(nil, in: listed.window) }
        toggle.button.layoutSubtreeIfNeeded()
        #expect(toggle.isPreviewing, "the pointer on the pin shows no preview")
        #expect(mark.alphaValue < 0.01, "the pin still draws under the Unpin preview")
        row.updateLayer()
        #expect(mark.alphaValue < 0.01, "a repaint put the pin back under the Unpin preview")
        PointerHover.setDebugPointer(nil, in: listed.window)
        toggle.button.layoutSubtreeIfNeeded()
        #expect(!toggle.isPreviewing, "the preview stays after the pointer left")
        #expect(abs(mark.alphaValue - rest) < 0.01, "the pin did not come back after the preview")
    }
}
