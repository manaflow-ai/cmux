import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// Leo 2026-11-05, on a workspace group with no color that drew exactly like the ungrouped rows around it: "if you're
/// gonna allow the no color option ... you might as well have it be at least slightly distinguishing from, like,
/// literally depicting it as if it were unhovered", "a differently highlighted, differently refracted, differently
/// transparented thing ... a grouped up thing", and "we're not necessarily into that indentation thing". A group with
/// no color draws one neutral block behind its header and members (`sidebar.noColorGroup`), under the rows' own hover
/// and selection, with no hue and no indent; a colored group keeps its rail (#32198 and #32685 stand: no color is
/// never a hue).
@MainActor @Suite(.serialized, .closesItsWindows) struct NoColorGroupBlockTests {
    static let open = GroupID("g-plain")
    static let folded = GroupID("g-plain-folded")
    static let colored = GroupID("g-blue")
    static let members = [WorkspaceID("p-1"), WorkspaceID("p-2"), WorkspaceID("p-3")]
    static let loose = WorkspaceID("loose")

    static func withLook(_ look: SidebarNoColorGroupLook, _ body: () throws -> Void) throws {
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register(SidebarTunables.all)
        let key = SidebarNoColorGroupLook.tunable.key
        defer { TunableStore.shared.set(key, nil) }
        try #require(TunableStore.shared.set(key, look.tunableValue) == look.tunableValue)
        try body()
    }

    /// An ungrouped row, an open group with no color (its second member selected), a collapsed one, and a blue group.
    static func sidebar(background: SidebarGroupBackgroundStyle = .auto) -> (SidebarView, NSWindow) {
        _ = NSApplication.shared
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let plain = SidebarGroup(id: open, name: "No color", custom: GroupTint.noneWire,
                                 workspaces: members.map { SidebarWorkspace(id: $0, title: $0.rawValue) })
        let shut = SidebarGroup(id: folded, name: "Folded", custom: GroupTint.noneWire, isCollapsed: true,
                                workspaces: [SidebarWorkspace(id: WorkspaceID("f-1"), title: "folded")])
        let blue = SidebarGroup(id: colored, name: "Blue", color: .blue, workspaces: [SidebarWorkspace(id: WorkspaceID("b-1"), title: "b")])
        let model = SidebarModel(sections: [
            SidebarSection(kind: .machine(machine), nodes: [.workspace(SidebarWorkspace(id: loose, title: "scratch")),
                                                            .group(plain), .group(shut), .group(blue)]),
        ], activeWorkspaceID: members[1])
        let design = DesignSettings()
        design.sidebarSections.groupHeaderBackground = background
        let sidebar = SidebarView(model: model, design: design)
        let window = NSWindow(contentRect: NSRect(x: 100, y: 100, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
        window.contentView = root
        sidebar.frame = root.bounds
        root.addSubview(sidebar)
        window.orderFrontRegardless()
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        sidebar.list.rowViews.values.forEach { $0.layoutSubtreeIfNeeded() }
        return (sidebar, window)
    }

    static func lineView(_ sidebar: SidebarView, _ group: GroupID) throws -> GroupLineView {
        let frame = try #require(sidebar.list.groupLineViews.shown[group]?.frame, "\(group) has no line view")
        return try #require(GroupPaletteDefaultTests.views(GroupLineView.self, in: sidebar).first { $0.frame == frame })
    }

    @Test func untintedGlassIsTheDefault() {
        #expect(SidebarNoColorGroupLook.tunable.defaultValue == .glass)
        #expect(SidebarGroupGlass.tunable.defaultValue != .solid, "a group header is glass, not the opaque bar")
    }

    /// The block runs from the header's top to the last member's bottom at the header's x and width: no indent.
    @Test func anOpenGroupWithNoColorDrawsOneBlockBehindItsHeaderAndMembers() throws {
        try Self.withLook(.glass) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let list = sidebar.list
            let header = try #require(list.rowViews[.group(Self.open)]).frame
            let last = try #require(list.rowViews[.workspace(Self.members[2])]).frame
            let first = try #require(list.rowViews[.workspace(Self.members[0])]).frame
            let scratch = try #require(list.rowViews[.workspace(Self.loose)]).frame
            let block = try Self.lineView(sidebar, Self.open)
            #expect(block.isBlock)
            #expect(block.frame == CGRect(x: header.minX, y: header.minY, width: max(header.maxX, last.maxX) - header.minX,
                                          height: last.maxY - header.minY), "block \(block.frame), header \(header), last \(last)")
            #expect(first.minX == scratch.minX, "members keep the ungrouped rows' left edge: no indent")
        }
    }

    /// A sidebar drag changes the list's width without reloading its rows. A block left at the old width draws a
    /// second rounded edge inside the wider header. A finishing fold must not put that edge back.
    @Test(arguments: [SidebarGroupBackgroundStyle.auto, .card])
    func groupEdgesFollowTheHeaderDuringLiveResize(_ background: SidebarGroupBackgroundStyle) throws {
        try Self.withLook(.glass) {
            let (sidebar, window) = Self.sidebar(background: background)
            defer { window.close() }
            let list = sidebar.list
            try #require(list.model.groupHeaderDetails.background == background)
            let reloads = list.reloads
            let outset = background.drawsCard ? SidebarStyle.groupRailReach : 0
            let openBlock = try Self.lineView(sidebar, Self.open)
            openBlock.updateLayer()
            for width in [CGFloat(224), 360, 224] {
                let reads = list.insetReads
                list.setFrameSize(NSSize(width: width, height: list.frame.height))
                #expect(list.insetReads - reads <= 1)
                #expect(list.reloads == reloads)
                for id in [Self.open, Self.folded, Self.colored] {
                    let header = try #require(list.rowViews[.group(id)]).frame
                    let view = try Self.lineView(sidebar, id)
                    let stored = try #require(list.groupLineViews.lines.first { $0.group == id })
                    #expect(stored.frame == view.frame)
                    if id == Self.colored && !background.drawsCard {
                        #expect(view.frame.minX == SidebarGroupLine.railX(header))
                        #expect(view.frame.width == SidebarStyle.groupBarWidth)
                        continue
                    }
                    #expect(view.isBlock)
                    #expect(view.frame.minX == header.minX - outset)
                    #expect(view.frame.maxX == header.maxX + outset)
                }
                list.groupLineViews.land()
                let header = try #require(list.rowViews[.group(Self.open)]).frame
                #expect(openBlock.frame.width == header.width + 2 * outset)
                if !background.drawsCard {
                    openBlock.layoutSubtreeIfNeeded()
                    #expect(!openBlock.rim.isHidden)
                    #expect(openBlock.rim.frame == openBlock.bounds)
                    let stroke = try #require(openBlock.rim.gradient.mask as? CAShapeLayer)
                    let path = try #require(stroke.path)
                    #expect(abs(path.boundingBoxOfPath.width - header.width) < 2)
                }
            }
        }
    }

    /// A nested group drawn as its one workspace has no header to look up. Narrowing the list also caps its indent.
    @Test(arguments: SidebarGroupBackgroundStyle.allCases)
    func resizingNestedGroupsMatchesAFreshLayout(_ background: SidebarGroupBackgroundStyle) throws {
        try Self.withLook(.glass) {
            let parent = SidebarGroup(id: Self.open, name: "Parent", custom: GroupTint.noneWire,
                                      workspaces: [SidebarWorkspace(id: Self.members[0], title: "First")])
            var child = SidebarGroup(id: Self.folded, name: "Solo", custom: GroupTint.noneWire,
                                     workspaces: [SidebarWorkspace(id: Self.members[1], title: "Solo")])
            child.parent = parent.id
            child.depth = 1
            let (sidebar, window) = Self.sidebar(background: background)
            defer { window.close() }
            let list = sidebar.list
            try #require(list.model.groupHeaderDetails.background == background)
            let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
            list.model.sections = [SidebarSection(kind: .machine(machine), nodes: [.group(parent), .group(child)])]
            list.reload(animated: false, fromModel: true)
            let solo = try #require(list.displayed.row(for: .workspace(Self.members[1])))
            try #require(solo.standsForGroup)
            for width in [CGFloat(155), 360] {
                list.setFrameSize(NSSize(width: width, height: list.frame.height))
                let expected = list.groupLines(list.displayed)
                #expect(expected.count == 2)
                #expect(list.groupLineViews.lines == expected)
                for line in expected {
                    let frames = list.groupLineViews.views(for: line.group).map(\.frame)
                    #expect(frames.contains(line.frame))
                    if let rail = line.rail { #expect(frames.contains(rail)) }
                }
            }

            // The rows can disappear before the fade finishes. Retain the actual views and remove their anchors.
            let views = list.groupLineViews.views(for: child.id)
            let previous = list.displayed
            let motion = list.groupLineViews.update([], from: list.groupLineViews.lines, in: list,
                                                    above: list.decorations, animated: true)
            defer { motion.leaving.forEach { $0.removeFromSuperview() } }
            try #require(!views.isEmpty)
            for view in views { try #require(motion.leaving.contains { $0 === view }) }
            list.displayed = .empty
            list.setFrameSize(NSSize(width: 155, height: list.frame.height))
            list.displayed = previous
            let expected = try #require(list.groupLines(previous).first { $0.group == child.id })
            let frames = views.map(\.frame)
            #expect(frames.contains(expected.frame))
            if let rail = expected.rail { #expect(frames.contains(rail)) }
        }
    }

    @Test(.enabled("needs an awake display for the closing spring") {
        await SidebarInsertWhileDisplayAsleepTests.animatesHere()
    })
    func resizingWhileAMemberClosesPreservesItsFold() throws {
        let previous = Motion.reduceMotionOverride
        Motion.reduceMotionOverride = false
        defer { Motion.reduceMotionOverride = previous }
        let (sidebar, window) = Self.sidebar()
        defer { window.close() }
        let list = sidebar.list
        list.setFrameSize(NSSize(width: 224, height: list.frame.height))
        let key = SidebarRowKey.workspace(Self.members[0])
        let member = try #require(list.rowViews[key])
        list.model.noteUserIntent()
        list.model.setGroupCollapsed(Self.open, true)
        try #require(list.rowViews[key] == nil && member.superview === list)
        let clip = try #require(member.layer?.mask)
        try #require(clip.name == SidebarListView.foldClipName)
        let slot = clip.frame
        let before = member.frame
        for width in [CGFloat(360), 224] {
            list.setFrameSize(NSSize(width: width, height: list.frame.height))
            let header = try #require(list.rowViews[.group(Self.open)]).frame
            #expect(member.frame.maxX == header.maxX)
            #expect(member.closingEnd?.maxX == header.maxX)
            #expect(member.frame.minY == before.minY)
            #expect(member.frame.height == before.height)
            #expect(member.layer?.mask === clip)
            #expect(clip.frame.width == list.bounds.width)
            #expect(clip.frame.minY == slot.minY)
            #expect(clip.frame.height == slot.height)
        }
    }

    /// Exercise the interval between the start of a fold or drag and its completion without relying on a spring timer.
    @Test func resizingDuringFoldKeepsTheClipAndAlignsTheFadingBlock() throws {
        try Self.withLook(.glass) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let list = sidebar.list
            let block = try Self.lineView(sidebar, Self.open)
            let layer = try #require(block.layer)
            let clip = CALayer()
            clip.name = SidebarListView.foldClipName
            clip.frame = CGRect(x: -block.frame.minX, y: 4, width: list.bounds.width, height: 37)
            layer.mask = clip
            list.setFrameSize(NSSize(width: 360, height: list.frame.height))
            #expect(layer.mask === clip)
            #expect(clip.frame.width == list.bounds.width)
            #expect(clip.frame.minY == 4)
            #expect(clip.frame.height == 37)

            let current = list.groupLineViews.lines
            let motion = list.groupLineViews.update(current.filter { $0.group != Self.open }, from: current,
                                                    in: list, above: list.decorations, animated: true)
            defer { motion.leaving.forEach { $0.removeFromSuperview() } }
            try #require(motion.leaving.contains { $0 === block })
            let before = block.frame
            list.setFrameSize(NSSize(width: 224, height: list.frame.height))
            let header = try #require(list.rowViews[.group(Self.open)]).frame
            #expect(block.superview === list)
            #expect(block.frame.maxX == header.maxX)
            #expect(block.frame.minY == before.minY)
            #expect(block.frame.height == before.height)
            #expect(layer.mask === clip)
            #expect(clip.frame.width == list.bounds.width)
        }
    }

    @Test func aCollapsedGroupWithNoColorBlocksItsHeader() throws {
        try Self.withLook(.glass) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let header = try #require(sidebar.list.rowViews[.group(Self.folded)]).frame
            let block = try Self.lineView(sidebar, Self.folded)
            #expect(block.isBlock)
            #expect(block.frame == header)
        }
    }

    /// Hover and selection are the rows' own fills: the block sits under every row, below the list's decorations.
    @Test func theBlockSitsUnderEveryRow() throws {
        try Self.withLook(.glass) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let list = sidebar.list
            let block = try Self.lineView(sidebar, Self.open)
            let index = try #require(list.subviews.firstIndex(of: block))
            let decorations = try #require(list.subviews.firstIndex(of: list.decorations))
            #expect(index < decorations)
            for row in list.rowViews.values {
                #expect(index < (list.subviews.firstIndex(of: row) ?? .max), "a row draws under the block")
            }
        }
    }

    @Test func aColoredGroupKeepsItsRail() throws {
        try Self.withLook(.glass) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let rail = try Self.lineView(sidebar, Self.colored)
            #expect(!rail.isBlock)
            #expect(rail.frame.width == SidebarStyle.groupBarWidth)
        }
    }

    @Test func thePlainLookDrawsNothing() throws {
        try Self.withLook(.plain) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            #expect(sidebar.list.groupLineViews.shown[Self.folded] == nil)
            if let line = sidebar.list.groupLineViews.lines.first(where: { $0.group == Self.open }) {
                #expect(!line.isBlock)
            }
        }
    }

    /// Every look is the shared `group` surface role's veil (`SurfaceRole.group`), no hue, fainter than a hovered row, so
    /// an uncolored group never reads as hovered and a hover over it still shows; the glass look adds the role's rim.
    @Test func everyLookIsTheGroupRolesVeilUnderTheHover() throws {
        for look in [SidebarNoColorGroupLook.tray, .glass, .lit] {
            try Self.withLook(look) {
                for (name, scope) in try GroupPaletteDefaultTests.themes() where name != "wallpaper" {
                    let (sidebar, window) = Self.sidebar()
                    defer { window.close() }
                    scope.root(sidebar)
                    let block = try Self.lineView(sidebar, Self.open)
                    block.updateLayer()
                    let role = FloatingGlassStyle.group.look(isDark: scope.tokens.isDark).veil
                    let fill = try #require(look == .lit
                        ? (block.layer?.sublayers?.compactMap { $0 as? CAGradientLayer }.first?.colors as? [CGColor])?.last
                        : block.layer?.backgroundColor)
                    let ns = try #require(NSColor(cgColor: fill)?.usingColorSpace(.sRGB))
                    #expect(abs(ns.redComponent - role.white) < 0.01 && abs(ns.blueComponent - role.white) < 0.01, "\(look) \(name): not the role's grey")
                    #expect(abs(ns.alphaComponent - role.alpha) < 0.01, "\(look) \(name): alpha \(ns.alphaComponent), the role's \(role.alpha)")
                    #expect(ns.alphaComponent < 0.9 * SurfaceRole.nearOpaque, "\(look) \(name): glass, never opaque")
                    #expect(block.rim.isHidden == (look != .glass), "\(look) \(name): the rim")
                }
            }
        }
    }

    /// Leo 2026-11-07, on a tall uncolored group: "we want to make sure probably that we don't have this right edge going
    /// on ... for the groupings". The glass rim lights the block's top and corners and is gone within the first row, so
    /// no hairline runs down the grouped rows' sides.
    @Test func theRimDrawsNoEdgeDownTheGroupsSides() throws {
        try Self.withLook(.glass) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let block = try Self.lineView(sidebar, Self.open)
            block.updateLayer()
            block.layoutSubtreeIfNeeded()
            block.rim.layoutSubtreeIfNeeded()
            #expect(!block.rim.isHidden)
            #expect(block.frame.height > 2 * SidebarDensityTokens.rowHeight, "the block spans its members")
            let colors = try #require(block.rim.gradient.colors as? [CGColor])
            let end = try #require(colors.last.flatMap(NSColor.init(cgColor:)))
            #expect(end.alphaComponent == 0, "the rim still shows at the block's bottom: \(end)")
            let fadeEnd = try #require(block.rim.gradient.locations?.last).doubleValue * block.rim.bounds.height
            #expect(fadeEnd <= SidebarDensityTokens.rowHeight + 0.5, "the rim runs \(fadeEnd) pt down the sides")
        }
    }

    /// The pane holds a group's trailing Done, Archived and Show more rows (router review F2); the rail of a colored
    /// group still ends at its last member.
    @Test func thePaneRunsToTheGroupsFoldRows() {
        let id = GroupID("g-fold")
        func row(_ key: SidebarRowKey, _ y: CGFloat) -> SidebarRow {
            SidebarRow(key: key, y: y, height: 24, section: .pinned, group: id, siblingIndex: 0, parentIndex: nil,
                       isLastInGroup: false, isCollapsed: false, childCount: 0, groupColor: nil)
        }
        let fold = SidebarDoneFoldID(section: .pinned, group: id)
        let rows = [row(.group(id), 0), row(.workspace(WorkspaceID("m")), 26), row(.doneFold(fold), 52), row(.showMore(fold), 78)]
        let frame: (SidebarRow) -> CGRect = { CGRect(x: 8, y: $0.y, width: 200, height: $0.height) }
        func line(_ group: SidebarGroup) -> SidebarGroupLine? {
            SidebarGroupLine.lines(rows, colors: [id: group], blocks: true, frame: frame).first { $0.group == id }
        }
        let pane = line(SidebarGroup(id: id, name: "plain", custom: GroupTint.noneWire, workspaces: []))
        #expect(pane?.isBlock == true)
        #expect(pane?.frame.maxY == 102, "the pane ends at \(String(describing: pane?.frame.maxY)), the Show more row at 102")
        let rail = line(SidebarGroup(id: id, name: "blue", color: .blue, workspaces: []))
        #expect(rail?.isBlock == false)
        #expect(rail?.frame.maxY == 50, "the rail still ends at the last member")
    }

    /// Under Reduce Transparency the pane is the role's opaque fallback: no rim, a hairline.
    @Test func reduceTransparencyDrawsTheOpaqueFallback() throws {
        ReduceTransparency.shared.override = true
        defer { ReduceTransparency.shared.override = nil }
        try Self.withLook(.glass) {
            let (sidebar, window) = Self.sidebar()
            defer { window.close() }
            let block = try Self.lineView(sidebar, Self.open)
            block.updateLayer()
            #expect(block.rim.isHidden)
            #expect(NSColor(cgColor: try #require(block.layer?.backgroundColor))?.alphaComponent == 1)
            #expect((block.layer?.borderWidth ?? 0) > 0)
        }
    }
}
