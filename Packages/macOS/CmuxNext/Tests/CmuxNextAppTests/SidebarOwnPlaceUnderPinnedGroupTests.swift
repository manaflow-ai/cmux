import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// A pinned row right under a pinned group, dragged and brought back, through the path the app uses: the block's
/// item drag (`SidebarListView.dragTile`) with mouse events, and the sidebar document's drop rule.
///
/// Found in a running copy, 2026-12-09: the pinned row right under a pinned group, pressed, carried up one row and
/// back, still read "last in the group" at the point it was pressed at, and the release made it a member of the
/// group. On the way up it had stayed "under the group" for half a row, whatever it covered. A list row at a
/// group's end names its own place to the rule (`SidebarListView.holdOrigin`); a block's item named none.
///
/// The real list: Home's block; Pinned with the pinned workspace `t`, the pinned group `pg` (`ma`, `mb`, `ml`) and
/// the pinned workspaces under it; two loose rows. Each test reads the place the drag holds after every move.
@MainActor @Suite(.serialized, .closesItsWindows,
                  .enabled(if: SidebarGroupEndHomeRule.isLinked, "the linked reducer library does not read a drag's own place: build it from this source"))
struct SidebarOwnPlaceUnderPinnedGroupTests {
    static let group = GroupID("pg")
    static let machineSection = "sec_m_local"

    static func pin(_ name: String) -> LayoutItem {
        LayoutItem(id: LayoutItemID("itm_pin_\(name)"), ref: .workspace("local:ws-pin-\(name)"))
    }

    init() { Motion.reduceMotionOverride = true }

    /// The list, its window and every drop the document was sent. The document half takes a drop of a pinned row
    /// anywhere in Pinned (beside a pinned row, beside the group, into it, beside its members) and nowhere else, as
    /// the reducer does for a pinned workspace; it records a drop instead of moving anything.
    @MainActor final class Rig {
        let list: SidebarListView
        let window: NSWindow
        private(set) var drops: [([String], SidebarDocTarget)] = []

        /// `under`: the pinned workspaces after the group, in order.
        init(under: [String]) {
            _ = NSApplication.shared
            TunableStore.shared.activate(file: nil)
            TunableStore.shared.register(SidebarTunables.all)
            let home = LayoutItem(id: LayoutItemID("itm_home"), ref: SidebarLayoutDocument.homeRef)
            let pins = (["t"] + under).map { SidebarOwnPlaceUnderPinnedGroupTests.pin($0) }
            let top = LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, arrangement: .list, items: [home])
            let pinned = SidebarLayoutDocument.pinnedSection(items: pins)
            var infos: [LayoutItemID: SidebarItemInfo] = [home.id: .fallback(for: home)]
            for pin in pins {
                var info = SidebarItemInfo(title: pin.id.rawValue, symbol: "textformat")
                info.textOnly = true
                info.workspace = WorkspaceID(pin.ref.value.replacingOccurrences(of: "local:", with: ""))
                infos[pin.id] = info
            }
            let group = SidebarOwnPlaceUnderPinnedGroupTests.group
            let members = ["ma", "mb", "ml"].map { SidebarWorkspace(id: WorkspaceID($0), title: $0) }
            let loose = ["x", "y"].map { SidebarWorkspace(id: WorkspaceID($0), title: $0) }
            let model = SidebarModel(sections: [
                SidebarSection(kind: .custom(SidebarCustomSection(id: top.id.rawValue)), nodes: []),
                SidebarSection(kind: .custom(SidebarCustomSection(id: pinned.id.rawValue)),
                               nodes: [.group(SidebarGroup(id: group, name: "PG", color: .green, workspaces: members))]),
                SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: loose.map { .workspace($0) }),
            ])
            list = SidebarListView(model: model)
            var metrics = SidebarRegionMetrics.standard
            metrics.trailingTrim = SidebarStyle.rowTrailingTrim
            // The band in the document's order: `t`, the group, the rows after it. The list cuts it into the leading
            // block and the run under the group's rows (`SidebarBandRuns`).
            let order = [pins[0].id.rawValue, group.rawValue] + pins.dropFirst().map(\.id.rawValue)
            let cut = SidebarBandRuns.cut([top, pinned], orders: [pinned.id.rawValue: order], groups: model.bandGroups)
            list.blocks = SidebarListBlocks(sections: cut.sections, bands: cut.bands, infos: infos, collapsed: [], look: .quiet,
                                            metrics: metrics, drawsLines: false, appHeights: [:])
            let machineSection = SidebarOwnPlaceUnderPinnedGroupTests.machineSection
            let inPinned = [pinned.id.rawValue, group.rawValue] + pins.map(\.id.rawValue) + members.map { "itm_" + $0.id.rawValue }
            let elsewhere = [home.id.rawValue, top.id.rawValue, machineSection] + loose.map { "itm_" + $0.id.rawValue }
            model.docDrag = SidebarDocDrag(item: { key in
                switch key {
                case let .workspace(id): "itm_" + id.rawValue
                case let .group(id): id.rawValue // a group's document id is its own id, as in the app
                default: nil
                }
            }, section: { id in
                switch id {
                case .machine: machineSection
                case let .custom(custom): custom
                default: nil
                }
            }, begin: { dragged in
                var table: [String: SidebarDocAcceptance] = [:]
                for key in inPinned {
                    table[key] = dragged.contains(key) ? SidebarDocAcceptance(before: false, into: false, after: false, refusal: "self")
                        : SidebarDocAcceptance(before: true, into: true, after: true)
                }
                for key in elsewhere { table[key] = SidebarDocAcceptance(before: false, into: false, after: false, refusal: "pinned") }
                return table
            }, drop: { _, _ in })
            window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            // The list is a scroll view's document, as the sidebar hosts it: bare in a root view it sizes itself to its
            // rows, and the lift's shorter rows moved its top in the window, so the first move read 30 pt off the pointer.
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 260, height: 600))
            scroll.drawsBackground = false
            window.contentView = scroll
            scroll.tile()
            list.frame = NSRect(origin: .zero, size: scroll.contentSize)
            scroll.documentView = list
            // The drop half records what it is sent (set after `self` is whole).
            model.docDrag?.drop = { [unowned self] items, target in drops.append((items, target)) }
            list.leftButtonIsDown = { false }
            window.orderFrontRegardless()
            settle()
            // The pointer is outside the window: no row draws the pointer's hover.
            PointerHover.setDebugPointer(nil, in: window)
        }

        func settle() {
            list.reload(animated: false)
            list.layoutSubtreeIfNeeded()
            list.rowViews.values.forEach { $0.layoutSubtreeIfNeeded() }
            for region in list.blockRegions { region.itemViews.values.forEach { $0.layoutSubtreeIfNeeded(); $0.layout() } }
        }

        /// The row view that draws the pinned workspace `name` now.
        func item(_ name: String) throws -> SidebarItemRowView {
            let id = SidebarOwnPlaceUnderPinnedGroupTests.pin(name).id
            let view = try #require(list.blockRegions.lazy.compactMap { $0.itemView(id) }.first, "no block draws \(id.rawValue)")
            view.layoutSubtreeIfNeeded()
            return view
        }

        /// A left mouse event of `type` at `point` (window coordinates).
        func mouse(_ type: NSEvent.EventType, at point: NSPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                            pressure: type == .leftMouseUp ? 0 : 1))
        }

        /// The place the drag holds for the pinned workspace `name`: "none" (no drag, or no place), "own" (a drop
        /// there leaves the row where it is), "in" (a member of the group), else the drop itself.
        func place(_ name: String) -> String {
            guard let target = list.drag?.docTarget else { return "none" }
            if list.dropKeepsPlace([SidebarOwnPlaceUnderPinnedGroupTests.pin(name).id.rawValue], target) { return "own" }
            return target.parent == SidebarOwnPlaceUnderPinnedGroupTests.group.rawValue ? "in" : "\(target)"
        }

        /// How far under the group's last member the pinned workspace `name` rests, and that member's height and
        /// the list's row spacing. The scene of every test: the row is one row spacing under the last member.
        func scene(_ name: String) throws -> (height: CGFloat, spacing: CGFloat) {
            let last = try #require(list.displayed.row(for: .workspace(WorkspaceID("ml"))), "the group lists no last member")
            let view = try item(name)
            let rest = list.convert(view.bounds, from: view)
            let spacing = list.displayed.rowSpacing
            try #require(abs(rest.minY - (last.y + last.height + spacing)) < 1,
                         "\(name) rests at \(rest.minY); the group's last member ends at \(last.y + last.height) and rows are \(spacing) apart")
            return (last.height, spacing)
        }

        func sent() -> String { "\(drops.map { "\($0.0) -> \($0.1)" })" }

        func finishFlights() {
            list.endLanding()
            settle()
        }
    }

    /// Presses the pinned workspace `name` at its centre and moves the pointer up the list a point a move, to each of
    /// `offsets` (points up from the press) in turn; returns the place read after each move. The drag stays held.
    static func carry(_ rig: Rig, _ name: String, to offsets: [Int]) throws -> (places: [String], view: SidebarItemRowView, start: NSPoint) {
        let view = try rig.item(name)
        let start = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        view.mouseDown(with: try rig.mouse(.leftMouseDown, at: start))
        var places: [String] = []
        for offset in offsets {
            // The window's y grows up.
            view.mouseDragged(with: try rig.mouse(.leftMouseDragged, at: NSPoint(x: start.x, y: start.y + CGFloat(offset))))
            places.append(rig.place(name))
        }
        return (places, view, start)
    }

    /// `places` as runs: "own x6, in x18".
    static func runs(_ places: [String]) -> String {
        var runs: [(String, Int)] = []
        for place in places {
            if runs.last?.0 == place { runs[runs.count - 1].1 += 1 } else { runs.append((place, 1)) }
        }
        return runs.map { "\($0.0) x\($0.1)" }.joined(separator: ", ")
    }

    /// The pinned row right under the group, with a pinned row under it, carried up one row and back. Its first
    /// move reads its own place. With a quarter of the group's last member and two points more under the card it is
    /// in the group, as a list row from under a group is (`SidebarGroupEndHomeDragTests`). Back at the point it was
    /// pressed at the place is its own again, and the release sends nothing.
    ///
    /// Before: its own place for half a row, in the group for two points, and on the way back "in the group" down to
    /// the press point, where the release made it a member.
    @Test func aPinnedRowUnderAPinnedGroupCarriedUpARowAndBackIsWhereItWas() throws {
        defer { Motion.reduceMotionOverride = nil }
        let rig = Rig(under: ["u", "v"])
        defer { rig.window.close() }
        let (height, spacing) = try rig.scene("u")
        let travel = Int(height.rounded()), joined = Int((spacing + height / 4).rounded(.up)) + 2
        try #require(joined < travel, "a row of \(height) pt, \(spacing) apart: the travel is too short to join")
        let offsets = Array(1...travel) + Array((0..<travel).reversed())
        let (places, view, start) = try Self.carry(rig, "u", to: offsets)
        let up = Array(places.prefix(travel)), back = Array(places.suffix(travel))
        let path = "up: \(Self.runs(up)); back: \(Self.runs(back))"
        #expect(rig.list.drag != nil, "the pinned row did not lift (\(path))")
        #expect(up.first { $0 != "none" } == "own", "its first move does not read its own place (\(path))")
        #expect(up[joined - 1] == "in", "\(joined) pt up it reads \(up[joined - 1]), not the group (\(path))")
        #expect(back.last == "own", "back at the press point it reads \(back.last ?? "nothing") (\(path))")
        view.mouseUp(with: try rig.mouse(.leftMouseUp, at: start))
        rig.finishFlights()
        #expect(rig.drops.isEmpty, "the release at the press point sent \(rig.sent()) (\(path))")
    }

    /// The last pinned row, right under the group, moved up as far as a press travels before it is a drag, held
    /// there for two more moves and let go: it stays under the group and nothing is sent. No pinned row is under
    /// it, so its own place has one name, "after the group". Before, that first move read "last in the group", and
    /// the release made the row a member.
    @Test func theLastPinnedRowUnderAPinnedGroupMovedAHairUpStaysUnderIt() throws {
        defer { Motion.reduceMotionOverride = nil }
        let rig = Rig(under: ["u"])
        defer { rig.window.close() }
        let (height, spacing) = try rig.scene("u")
        let hair = Int(SidebarPress.dragThreshold.rounded(.up))
        try #require(CGFloat(hair) < spacing + height / 6, "a press travels \(hair) pt before it drags: the row has joined by then")
        let (places, view, start) = try Self.carry(rig, "u", to: Array(1...hair) + [hair, hair])
        let path = Self.runs(places)
        #expect(rig.list.drag != nil, "the pinned row did not lift (\(path))")
        #expect(places.allSatisfy { $0 == "none" || $0 == "own" }, "it left its own place (\(path))")
        #expect(places.last == "own", "\(hair) pt up it reads \(places.last ?? "nothing") (\(path))")
        view.mouseUp(with: try rig.mouse(.leftMouseUp, at: NSPoint(x: start.x, y: start.y + CGFloat(hair))))
        rig.finishFlights()
        #expect(rig.drops.isEmpty, "the release sent \(rig.sent()) (\(path))")
    }
}
