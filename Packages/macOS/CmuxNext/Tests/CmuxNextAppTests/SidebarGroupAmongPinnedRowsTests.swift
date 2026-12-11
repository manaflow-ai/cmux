import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Aziz 2026-12-07: "amongst pinned workspaces and workspace groups at the top i should be able to reorder the pinned
/// rows amongst each other in any way i want". A pinned group dragged over a run of pinned workspaces had two places,
/// its own and above all of them: the run draws as one block row, and a dragged group's places are the gaps between
/// the list's top-level blocks. The group has a place between each pair of pinned workspaces, the drop there names
/// the workspace it lands after, and no pinned workspace moves when the group lifts.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarGroupAmongPinnedRowsTests {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
    static let home = LayoutItem(id: LayoutItemID("itm_home"), ref: SidebarLayoutDocument.homeRef)
    static let pins = ["a", "b", "c"].map { LayoutItem(id: LayoutItemID("itm_pin_\($0)"), ref: .workspace("local:ws-pin-\($0)")) }
    static let group = GroupID("pg")
    static let pinned = SidebarLayoutDocument.pinnedSectionID.rawValue

    /// Home's block, Pinned (three pinned workspaces, then the pinned group `pg` of two rows) and three loose rows.
    /// The document half takes a drop beside or into any row but the dragged ones and Home's section (a group has
    /// no place there), and records every drop it is sent instead of moving anything.
    @MainActor final class Rig {
        let list: SidebarListView
        let window: NSWindow
        let model: SidebarModel
        let top: LayoutSection
        let infos: [LayoutItemID: SidebarItemInfo]
        let metrics: SidebarRegionMetrics
        /// Every drop the document was sent: the moved items and the target.
        private(set) var drops: [([String], SidebarDocTarget)] = []

        init() {
            _ = NSApplication.shared
            TunableStore.shared.activate(file: nil)
            TunableStore.shared.register(SidebarTunables.all)
            let home = SidebarGroupAmongPinnedRowsTests.home, pins = SidebarGroupAmongPinnedRowsTests.pins
            let top = LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, arrangement: .list, items: [home])
            let pinned = SidebarLayoutDocument.pinnedSection(items: pins)
            var infos: [LayoutItemID: SidebarItemInfo] = [home.id: .fallback(for: home)]
            for pin in pins {
                var info = SidebarItemInfo(title: pin.id.rawValue, symbol: "textformat")
                info.textOnly = true
                info.workspace = WorkspaceID(pin.ref.value.replacingOccurrences(of: "local:", with: ""))
                infos[pin.id] = info
            }
            let members = ["g1", "g2"].map { SidebarWorkspace(id: WorkspaceID($0), title: $0) }
            let loose = ["x", "y", "z"].map { SidebarWorkspace(id: WorkspaceID($0), title: $0) }
            let model = SidebarModel(sections: [
                SidebarSection(kind: .custom(SidebarCustomSection(id: top.id.rawValue)), nodes: []),
                SidebarSection(kind: .custom(SidebarCustomSection(id: pinned.id.rawValue)),
                               nodes: [.group(SidebarGroup(id: SidebarGroupAmongPinnedRowsTests.group, name: "PG", color: .green, workspaces: members))]),
                SidebarSection(kind: .machine(SidebarGroupAmongPinnedRowsTests.machine), nodes: loose.map { .workspace($0) }),
            ])
            let list = SidebarListView(model: model)
            var metrics = SidebarRegionMetrics.standard
            metrics.trailingTrim = SidebarStyle.rowTrailingTrim
            list.blocks = SidebarListBlocks(sections: [top.id.rawValue: top, pinned.id.rawValue: pinned], infos: infos, collapsed: [],
                                            look: .quiet, metrics: metrics, drawsLines: false, appHeights: [:])
            let fixed: Set<String> = [home.id.rawValue, top.id.rawValue]
            let keys = [home.id.rawValue, top.id.rawValue, pinned.id.rawValue, "sec_m_local", "itm_pg"] + pins.map(\.id.rawValue)
                + (members + loose).map { "itm_" + $0.id.rawValue }
            model.docDrag = SidebarDocDrag(item: { key in
                switch key {
                case let .workspace(id): "itm_" + id.rawValue
                case .group: "itm_pg"
                default: nil
                }
            }, section: { id in
                switch id {
                case .machine: "sec_m_local"
                case let .custom(custom): custom
                default: nil
                }
            }, begin: { dragged in
                Dictionary(uniqueKeysWithValues: keys.map { key in
                    (key, dragged.contains(key) ? SidebarDocAcceptance(before: false, into: false, after: false, refusal: "self")
                        : fixed.contains(key) ? SidebarDocAcceptance(before: false, into: false, after: false, refusal: "fixed")
                        : SidebarDocAcceptance(before: true, into: true, after: true))
                })
            }, drop: { _, _ in })
            let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 260, height: 600), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
            window.contentView = root
            list.frame = root.bounds
            root.addSubview(list)
            self.list = list
            self.window = window
            self.model = model
            self.top = top
            self.infos = infos
            self.metrics = metrics
            // The drop half records what it is sent (set after `self` is whole).
            model.docDrag?.drop = { [unowned self] items, target in drops.append((items, target)) }
            list.leftButtonIsDown = { false }
            window.orderFrontRegardless()
            list.reload(animated: false)
            list.layoutSubtreeIfNeeded()
        }

        /// Where each item row of a block draws, in the list's coordinates.
        var itemFrames: [String: NSRect] {
            var frames: [String: NSRect] = [:]
            for (block, rows) in list.blockItemFrames() {
                guard let row = list.displayed.row(for: .block(block)) else { continue }
                for item in rows {
                    if case let .item(id, _) = item.kind { frames[id.rawValue] = item.frame.offsetBy(dx: 0, dy: row.y) }
                }
            }
            return frames
        }

        /// Lifts the pinned group by its header; returns the press point.
        func lift() throws -> NSPoint {
            let group = SidebarGroupAmongPinnedRowsTests.group
            let header = try #require(list.displayed.row(for: .group(group)), "the pinned group draws no header")
            let start = NSPoint(x: 80, y: header.y + header.height / 2)
            list.press = SidebarPress(key: .group(group), point: start)
            list.beginDrag(try #require(list.press))
            let drag = try #require(list.drag, "the group did not lift")
            try #require(drag.group != nil && drag.docItems != nil, "not a document group drag")
            return start
        }

        /// The place the card stands in now, read from the drop it makes there: "after:ITEM" or "before:ITEM" in
        /// Pinned; nil where the card's slot takes no drop.
        var place: String? {
            guard let held = list.drag?.group, let target = held.slots.drop(at: held.slot)?.doc else { return nil }
            guard target.section == SidebarGroupAmongPinnedRowsTests.pinned, target.parent == nil else { return "elsewhere:" + target.section }
            return target.before.map { "before:" + $0 } ?? target.after.map { "after:" + $0 } ?? "into"
        }

        /// Moves the pointer up from `start` in 2 pt steps, to the list's top or until `stop` takes the card's place;
        /// returns the places the card stood in, in order.
        func moveUp(from start: NSPoint, until stop: (String?) -> Bool = { _ in false }) -> [String] {
            var places = [place].compactMap(\.self)
            var y = start.y
            while y > 2, !stop(place) {
                y = max(2, y - 2)
                list.updateDrag(windowPoint: list.convert(NSPoint(x: start.x, y: y), to: nil))
                let now = place
                if let now, places.last != now { places.append(now) }
            }
            return places
        }
    }

    static func near(_ a: NSRect?, _ b: NSRect?) -> Bool {
        guard let a, let b else { return false }
        return abs(a.minX - b.minX) < 0.5 && abs(a.minY - b.minY) < 0.5 && abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5
    }

    /// The card goes up from the group's own place to the top of Pinned: it stands after each pinned workspace in
    /// turn, then before the first one. Before, it had its own place and the one above all of them. The lift itself
    /// moves no pinned workspace.
    @Test func aPinnedGroupHasAPlaceBetweenEachPairOfPinnedWorkspaces() throws {
        let rig = Rig()
        defer { rig.window.close() }
        let before = rig.itemFrames
        try #require(Self.pins.allSatisfy { before[$0.id.rawValue] != nil }, "Pinned's block draws \(before.keys.sorted())")
        let start = try rig.lift()
        let lifted = rig.itemFrames
        for pin in Self.pins.map(\.id.rawValue) {
            #expect(Self.near(before[pin], lifted[pin]),
                    "\(pin) drew at \(String(describing: before[pin])), with the group lifted at \(String(describing: lifted[pin]))")
        }
        let places = rig.moveUp(from: start)
        #expect(places == ["after:itm_pin_c", "after:itm_pin_b", "after:itm_pin_a", "before:itm_pin_a"], "the card stood in \(places)")
        rig.list.cancelDrag()
    }

    /// Released between the first and the second pinned workspace, the group's drop names the first one: one move,
    /// after it, in Pinned. When the drag is over the pinned workspaces draw in the section's own block again, and
    /// the document's new order (the band's runs as the sidebar cuts them) draws the group between the two: the
    /// first workspace in the leading block, the group's rows, the other two in the run after it.
    @Test func aPinnedGroupDropsBetweenTwoPinnedWorkspaces() throws {
        let rig = Rig()
        defer { rig.window.close() }
        let start = try rig.lift()
        let places = rig.moveUp(from: start) { $0 == "after:itm_pin_a" }
        guard places.last == "after:itm_pin_a" else {
            rig.list.cancelDrag()
            Issue.record("the card never stood after the first pinned workspace: it stood in \(places)")
            return
        }
        rig.list.finishDrag()
        #expect(rig.drops.count == 1, "the release sent \(rig.drops.count) drops")
        #expect(rig.drops.first?.0 == ["itm_pg"], "the release moved \(rig.drops.first?.0 ?? [])")
        let target = rig.drops.first?.1
        #expect(target?.section == Self.pinned && target?.parent == nil && target?.after == "itm_pin_a" && target?.before == nil,
                "the drop went to \(String(describing: target))")
        if let landing = rig.list.landing { rig.list.finishLand(landing, then: nil) }
        #expect(rig.list.blocks?.keys(of: Self.pinned) == [Self.pinned],
                "after the drag Pinned draws in the blocks \(rig.list.blocks?.keys(of: Self.pinned) ?? [])")

        // The document's order after the move, cut into the band's runs as the sidebar cuts it.
        let order = ["itm_pin_a", Self.group.rawValue, "itm_pin_b", "itm_pin_c"]
        let cut = SidebarBandRuns.cut([rig.top, SidebarLayoutDocument.pinnedSection(items: Self.pins)], orders: [Self.pinned: order],
                                      groups: rig.model.bandGroups)
        rig.list.blocks = SidebarListBlocks(sections: cut.sections, bands: cut.bands, infos: rig.infos, collapsed: [], look: .quiet,
                                            metrics: rig.metrics, drawsLines: false, appHeights: [:])
        rig.list.reload(animated: false)
        let run = SidebarBandRuns.key(section: Self.pinned, after: Self.group.rawValue)
        let drawn = rig.list.displayed.rows.map(\.key).filter { key in
            switch key {
            case let .block(id): id != SidebarLayoutDocument.topSectionID.rawValue
            case .group: true
            default: false
            }
        }
        #expect(drawn == [.block(Self.pinned), .group(Self.group), .block(run)], "Pinned draws \(drawn)")
        #expect(rig.list.blocks?.sections[Self.pinned]?.items.map(\.id.rawValue) == ["itm_pin_a"])
        #expect(rig.list.blocks?.sections[run]?.items.map(\.id.rawValue) == ["itm_pin_b", "itm_pin_c"])
        #expect(rig.list.settling == nil && rig.list.landing == nil, "the drop still settles")
    }

    /// The rule the list draws by while a group is dragged: each run of two items or more keeps its first item in its
    /// own block and gives every later one a block of its own, in order, under a key no group's run has. A run of
    /// one item and the section's order stay as they are, and cutting twice changes nothing more.
    @Test func aRunIsCutIntoItsFirstItemAndOneLinePerLaterItem() {
        let band = SidebarBandRuns(section: "s", items: ["a", "b", "c", "d", "e"], groups: ["g", "h"], order: ["a", "b", "g", "c", "d", "h", "e"])
        #expect(band.runs.map(\.items) == [["a", "b"], ["c", "d"], ["e"]])
        let lines = band.lined
        #expect(lines.runs.map(\.items) == [["a"], ["b"], ["c"], ["d"], ["e"]])
        #expect(lines.runs.map(\.key) == [
            "s", SidebarBandRuns.lineKey(section: "s", item: "b"),
            SidebarBandRuns.key(section: "s", after: "g"), SidebarBandRuns.lineKey(section: "s", item: "d"),
            SidebarBandRuns.key(section: "s", after: "h"),
        ])
        #expect(lines.runs.map { SidebarBandRuns.isLine($0.key) } == [false, true, false, true, false])
        #expect(lines.runs.allSatisfy { SidebarBandRuns.section(ofKey: $0.key) == "s" })
        #expect(lines.run(of: "d")?.key == SidebarBandRuns.lineKey(section: "s", item: "d"))
        #expect(lines.sequence == band.sequence)
        #expect(lines.lined == lines)
        // The layout puts a run whose key names no group of the section under the run before it: a line's key
        // names none, whatever the groups are called.
        #expect(SidebarBandRuns.group(ofKey: SidebarBandRuns.lineKey(section: "s", item: "b")) != "b")
    }
}
