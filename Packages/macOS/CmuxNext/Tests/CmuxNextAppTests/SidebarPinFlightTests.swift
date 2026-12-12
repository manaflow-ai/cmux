import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// Pin and Unpin move the workspace's row to its new place (Lucas 2026-12-01: "we need to make the pinning animation
/// smoother"; `SidebarListView+PinFlight`): a card of the row flies from where it was to its new slot, and the new
/// row stays hidden under the card until it arrives. The real list with the Pinned block
/// (`SidebarHomePinnedDragHarness`), changed as the sidebar pass changes it: the machine list and the blocks together,
/// then one animated reload.
@MainActor @Suite(.serialized, .closesItsWindows)
struct SidebarPinFlightTests {
    typealias Harness = SidebarHomePinnedDragHarness
    static let cpu = Harness.loose[0]
    static let cpuItem = LayoutItem(id: LayoutItemID("itm_pin_cpu"), ref: .workspace("local:ws-cpu"))
    static let perf = WorkspaceID("ws-pin-perf")

    init() { Motion.reduceMotionOverride = false }

    /// The machine list's rows after `change`, the blocks' Pinned after `pins`, shown by one animated reload.
    static func show(_ h: Harness, rows change: (inout [SidebarNode]) -> Void, pins: (inout [LayoutItem], inout [LayoutItemID: SidebarItemInfo]) -> Void) throws {
        var blocks = try #require(h.list.blocks)
        var pinned = try #require(blocks.sections[SidebarDocStore.pinnedSection])
        pins(&pinned.items, &blocks.infos)
        blocks.sections[SidebarDocStore.pinnedSection] = pinned
        h.list.blocks = blocks
        h.list.model.sections = h.list.model.sections.map { section in
            guard case .machine = section.id else { return section }
            var section = section
            change(&section.nodes)
            return section
        }
        h.list.reload(animated: true)
    }

    /// The card's frame and the frame of the list row it stands for, before the change.
    static func rowFrame(_ h: Harness, _ id: WorkspaceID) throws -> CGRect {
        let view = try #require(h.list.rowViews[.workspace(id)], "no row draws \(id.rawValue)")
        return h.list.convert(view.bounds, from: view).clippedX(to: h.list.bounds)
    }

    @Test func pinFliesTheRowIntoPinnedAndHoldsTheNewRowUntilItLands() throws {
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness()
        defer { h.close() }
        guard Motion.canAnimate(in: h.list) else { return } // a window with no screen animates nothing: no flight
        let from = try Self.rowFrame(h, Self.cpu)
        try Self.show(h, rows: { nodes in
            nodes.removeAll { if case let .workspace(ws) = $0 { ws.id == Self.cpu } else { false } }
        }, pins: { items, infos in
            items.append(Self.cpuItem)
            var info = SidebarItemInfo(title: "cpu", symbol: "textformat")
            info.textOnly = true
            info.workspace = Self.cpu
            infos[Self.cpuItem.id] = info
        })
        let flight = try #require(h.list.landing, "Pin started no flight")
        // The card spans the list's width on the row's line (`cardFrame`, #73048): only the name and pin move across it.
        #expect(flight.flightStart?.minY == from.minY && flight.flightStart?.height == from.height,
                "the card did not start on the row: \(String(describing: flight.flightStart)) vs \(from)")
        #expect(flight.flightStart?.minX == h.list.bounds.minX && flight.flightStart?.width == h.list.bounds.width,
                "the card does not span the list: \(String(describing: flight.flightStart))")
        let pinned = try h.item(Self.cpuItem.id)
        #expect(pinned.alphaValue == 0, "the pinned row shows under the flying card")
        // The card pictured the new tile with its own inks, not the defaults it has before its first display (Lucas
        // 2026-12-02: "the title and the pin briefly turn white").
        #expect(pinned.title.textColor == pinned.performWithTheme { SidebarStyle.titleInk }, "the card pictured the tile's name in the default ink")
        #expect((pinned.pinSquareView as? NSImageView)?.contentTintColor == pinned.performWithTheme { Palette.textSecondary },
                "the card pictured the tile's pin in the default ink")
        #expect(h.list.rowViews[.workspace(Self.cpu)] == nil, "the list still draws the pinned workspace's row")
        h.finishFlights()
        #expect(try h.item(Self.cpuItem.id).alphaValue == 1, "the pinned row stays hidden after the card landed")
        h.expectEveryRowAtRest("after Pin")
    }

    @Test func unpinFliesTheRowBackToTheListAndHoldsItUntilItLands() throws {
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness()
        defer { h.close() }
        guard Motion.canAnimate(in: h.list) else { return }
        let source = try h.item(Harness.pins[0].id)
        let from = h.list.convert(source.bounds, from: source).clippedX(to: h.list.bounds)
        try Self.show(h, rows: { nodes in
            nodes.insert(.workspace(SidebarWorkspace(id: Self.perf, title: "perf")), at: 0)
        }, pins: { items, infos in
            items.removeAll { $0.id == Harness.pins[0].id }
            infos[Harness.pins[0].id] = nil
        })
        let flight = try #require(h.list.landing, "Unpin started no flight")
        #expect(flight.flightStart?.origin == from.origin, "the card did not start on the pinned row: \(String(describing: flight.flightStart)) vs \(from)")
        #expect(h.list.suppressed.contains(.workspace(Self.perf)), "the unpinned row shows under the flying card")
        h.finishFlights()
        #expect(h.list.rowViews[.workspace(Self.perf)]?.alphaValue == 1, "the unpinned row stays hidden after the card landed")
        h.expectEveryRowAtRest("after Unpin")
    }

    /// Two workspaces pinned in one change keep the plain motion: one card per flight.
    @Test func aBatchPinStartsNoFlight() throws {
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness()
        defer { h.close() }
        let both = Array(Harness.loose.prefix(2))
        try Self.show(h, rows: { nodes in
            nodes.removeAll { if case let .workspace(ws) = $0 { both.contains(ws.id) } else { false } }
        }, pins: { items, infos in
            for id in both {
                let item = LayoutItem(id: LayoutItemID("itm_pin_" + id.rawValue), ref: .workspace("local:" + id.rawValue))
                items.append(item)
                var info = SidebarItemInfo(title: id.rawValue, symbol: "textformat")
                info.workspace = id
                infos[item.id] = info
            }
        })
        #expect(h.list.landing == nil, "a batch pin started a flight")
        h.finishFlights()
        h.expectEveryRowAtRest("after a batch Pin")
    }

    /// A pinned workspace that closes leaves Pinned with no flight and no wait: the App no longer has it (its pin state
    /// is nil), so it is neither an Unpin nor half of one.
    @Test func closingAPinnedWorkspaceStartsNoFlightAndNoWait() throws {
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness()
        defer { h.close() }
        h.list.model.workspacePin = (isPinned: { _ in nil }, toggle: { _ in })
        try Self.show(h, rows: { _ in }, pins: { items, infos in
            items.removeAll { $0.id == Harness.pins[0].id }
            infos[Harness.pins[0].id] = nil
        })
        #expect(h.list.landing == nil, "closing a pinned workspace started an Unpin flight")
        #expect(h.list.pinFlights.until == nil, "closing a pinned workspace held the reload for a Pin's other half")
        h.finishFlights()
        h.expectEveryRowAtRest("after a pinned workspace closed")
    }

    /// The machine list as one group of the loose workspaces; `slackPinned`: slack pinned inside it, first.
    static func grouped(slackPinned: Bool) -> (inout [SidebarNode]) -> Void {
        { nodes in
            var members = Harness.loose.map { SidebarWorkspace(id: $0, title: $0.rawValue) }
            if slackPinned, let index = members.firstIndex(where: { $0.id == Harness.loose[1] }) {
                var slack = members.remove(at: index)
                slack.isPinnedInGroup = true
                members.insert(slack, at: 0)
            }
            nodes = [.group(SidebarGroup(id: GroupID("g-pin-flight"), name: "group", workspaces: members))]
        }
    }

    /// A pin inside a group flies as a pin to Pinned does (Lucas 2026-12-11: "we also need the same animation that normal
    /// workspaces have"): the row's card goes from its slot to its new place in the group, and the row, drawn the new
    /// way (with or without its leading pin), stays hidden under the card until it lands. Unpin flies back.
    @Test(arguments: [true, false])
    func aPinInsideAGroupFliesTheRowToItsNewPlace(_ pins: Bool) throws {
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness()
        defer { h.close() }
        guard Motion.canAnimate(in: h.list) else { return }
        let slack = Harness.loose[1]
        try Self.show(h, rows: Self.grouped(slackPinned: !pins), pins: { _, _ in })
        h.finishFlights()
        h.settle()
        let from = try Self.rowFrame(h, slack)
        try Self.show(h, rows: Self.grouped(slackPinned: pins), pins: { _, _ in })
        let flight = try #require(h.list.landing, "\(pins ? "Pin" : "Unpin") inside a group started no flight")
        #expect(flight.pinFlight?.inGroup == true && flight.pinFlight?.pins == pins, "the flight is not the group's \(pins ? "Pin" : "Unpin")")
        #expect(flight.flightStart?.minY == from.minY && flight.flightStart?.height == from.height,
                "the card did not start on the row: \(String(describing: flight.flightStart)) vs \(from)")
        let row = try #require(h.list.rowViews[.workspace(slack)] as? WorkspaceRowView, "the list no longer draws the row")
        #expect(row.alphaValue == 0, "the row shows under the flying card")
        #expect(row.pinMark.isHidden == !pins, "the row under the card is not drawn \(pins ? "pinned" : "unpinned")")
        h.finishFlights()
        #expect(h.list.rowViews[.workspace(slack)]?.alphaValue == 1, "the row stays hidden after the card landed")
        h.expectEveryRowAtRest("after \(pins ? "Pin" : "Unpin") inside a group")
    }

    /// A Pin or Unpin inside a group that moves no row reaches the list as a row patch, with no reload
    /// (`SidebarModel.writesRowsInPlace`, `patchRows`): it flies all the same, its card standing on the row and landing
    /// on it drawn the new way (Lucas 2026-12-11: "it still has no animation").
    @Test(arguments: [true, false])
    func aPinInsideAGroupInItsOwnPlaceFliesToo(_ pins: Bool) throws {
        defer { Motion.reduceMotionOverride = nil }
        let h = Harness()
        defer { h.close() }
        guard Motion.canAnimate(in: h.list) else { return }
        let slack = Harness.loose[1]
        try Self.show(h, rows: Self.grouped(slackPinned: false), pins: { _, _ in })
        h.finishFlights()
        h.settle()
        if !pins {
            var pinned = try #require(h.list.model.workspace(slack))
            pinned.isPinnedInGroup = true
            #expect(h.list.model.patchWorkspaces([pinned]), "the setup pin moved rows")
            h.finishFlights()
            h.settle()
        }
        var ws = try #require(h.list.model.workspace(slack))
        ws.isPinnedInGroup = pins
        h.list.model.noteUserIntent()
        #expect(h.list.model.patchWorkspaces([ws]), "the \(pins ? "Pin" : "Unpin") in place reloaded the list instead of patching the row")
        let flight = try #require(h.list.landing, "\(pins ? "Pin" : "Unpin") in place started no flight")
        #expect(flight.pinFlight?.inGroup == true && flight.pinFlight?.pins == pins, "the flight is not the group's \(pins ? "Pin" : "Unpin")")
        #expect(flight.landsOnModel, "the card did not land on the patched row")
        let row = try #require(h.list.rowViews[.workspace(slack)] as? WorkspaceRowView, "the list no longer draws the row")
        #expect(row.alphaValue == 0, "the row shows under the card")
        #expect(row.pinMark.isHidden == !pins, "the row under the card is not drawn \(pins ? "pinned" : "unpinned")")
        h.finishFlights()
        #expect(h.list.rowViews[.workspace(slack)]?.alphaValue == 1, "the row stays hidden after the card landed")
        h.expectEveryRowAtRest("after \(pins ? "Pin" : "Unpin") in place inside a group")
    }
}
