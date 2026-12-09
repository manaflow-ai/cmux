import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
@testable import CmuxNextTerminal
@testable import CmuxNextTerminalSharing
import Testing

/// Connected Devices on the Mac (Aziz, 2026-12-04): the dimensions chip and the tab's right-click
/// open one popover with the iPhone sheet's configuration, over one state. These pin the model the
/// App builds from the daemon's size state, that both entry points run the one action on the same
/// tab, that the menu row shows only while another view shows the terminal, and what the popover's
/// controls write.
@MainActor @Suite(.serialized) struct TerminalConnectedDevicesTests {
    /// This Mac's view (v1, Studio, 100×20), another window of it (v3), and a phone (v2, 50×30)
    /// that narrows the grid to 50 columns under Fit the Smallest Viewer while the Mac sets the rows.
    static let state = TerminalSizeState(
        generation: 7, cols: 50, rows: 20, owners: ["v1", "v2"], policy: TerminalSizePolicy(mode: "smallest"),
        reason: "smallest", participants: [
            TerminalSizeParticipant(id: "v1", deviceKind: "mac", deviceName: "Studio", viewport: CellSize(cols: 100, rows: 20)),
            TerminalSizeParticipant(id: "v2", deviceKind: "iphone", deviceName: "Maya's iPhone",
                                    viewport: CellSize(cols: 50, rows: 30), deviceID: "PHONE-1"),
            TerminalSizeParticipant(id: "v3", deviceKind: "mac", deviceName: "Studio"),
        ])

    // MARK: The model

    @Test func theModelNamesEveryViewAndWhoSetsTheGrid() {
        let sharing = TerminalSharingMap.sharing(Self.state, participant: "v1")
        #expect(sharing.grid == TerminalGridSize(columns: 50, rows: 20))
        #expect(sharing.devices.map(\.id) == ["v1", "v2", "v3"])
        #expect(sharing.devices.map(\.isThisView) == [true, false, false])
        #expect(sharing.devices.map(\.isThisMac) == [true, false, true], "a view of the same kind and name is this Mac's")
        #expect(sharing.devices.map(\.setsSize) == [true, true, false])
        #expect(sharing.devices[1].symbol == "iphone", "the phone's glyph from the shared device-kind table")
        #expect(sharing.devices[1].deviceID == "PHONE-1")
        #expect(sharing.devices[2].viewport == nil)
        #expect(sharing.isSharedElsewhere)
        #expect(sharing.anotherViewSetsSize)
        #expect(sharing.takeOverSetsLatest, "under smallest Take over sets last active first")
        #expect(sharing.title(of: sharing.devices[0]) == "This Mac")
        #expect(sharing.title(of: sharing.devices[1]) == "Maya's iPhone")
        #expect(sharing.title(of: sharing.devices[2]) == "This Mac, another window")
        #expect(sharing.detail(of: sharing.devices[1]) == "50×30")
        #expect(sharing.detail(of: sharing.devices[2]) == "Not showing it")
        #expect(sharing.reasonText() == "Fits the smallest viewer: This Mac and Maya's iPhone")
    }

    @Test func aTerminalOnlyThisViewShowsIsNotShared() {
        let alone = TerminalSizeState(generation: 1, cols: 100, rows: 20, owners: ["v1"], policy: TerminalSizePolicy(mode: "latest"),
                                      reason: "latest", participants: [Self.state.participants[0]])
        let sharing = TerminalSharingMap.sharing(alone, participant: "v1")
        #expect(!sharing.isSharedElsewhere)
        #expect(!sharing.anotherViewSetsSize)
        #expect(!sharing.takeOverSetsLatest)
    }

    @Test func theChipLeadsWithTheGlyphOfWhoSetsTheGrid() {
        func symbol(_ notice: TerminalSizeNotice) -> String { TerminalSharingMap.sizedFor(notice).symbol }
        #expect(symbol(TerminalSizeNotice(ownerName: "Pocket", ownerKind: "iphone", sameDevice: false, cols: 50, rows: 20, mode: "smallest")) == "iphone")
        #expect(symbol(TerminalSizeNotice(ownerName: "Tab", ownerKind: "ipad", sameDevice: false, cols: 50, rows: 20, mode: "latest")) == "ipad")
        #expect(symbol(TerminalSizeNotice(ownerName: "devbox", ownerKind: "tui", sameDevice: false, cols: 80, rows: 20, mode: "latest"))
            == TerminalSizedFor.genericSymbol, "a kind the shared table does not name draws its generic display")
        #expect(symbol(TerminalSizeNotice(ownerName: "Studio", ownerKind: "mac", sameDevice: true, cols: 80, rows: 20, mode: "latest"))
            == TerminalSizedFor.anotherWindowSymbol)
        #expect(symbol(TerminalSizeNotice(ownerName: nil, ownerKind: nil, sameDevice: false, cols: 80, rows: 24, mode: "fixed",
                                          reason: "fixed", fixedSize: true)) == TerminalSizedFor.fixedSymbol)
    }

    @Test func thePriorityOrderRanksEveryDeviceInSight() {
        let sharing = TerminalSharingMap.sharing(Self.state, participant: "v1")
        #expect(sharing.orderTokens([]) == ["mac", "device:PHONE-1"], "this Mac first, then the devices it does not rank")
        #expect(sharing.orderTokens(["device:PHONE-1", "device:GONE", "bad token"]) == ["device:PHONE-1", "device:GONE", "mac"],
                "the stored order first, an absent device keeps its slot, an invalid token goes")
        #expect(sharing.orderRow("device:PHONE-1").title == "Maya's iPhone")
        #expect(sharing.orderRow("device:GONE").title == "Another device")
        #expect(sharing.orderRow("mac").title == "This Mac")
        let many = (0..<40).map { "device:D\($0)" }
        #expect(sharing.orderTokens(many).count == TerminalSizeSharing.maxOrder)
        #expect(sharing.orderTokens(many).contains("mac"), "this Mac always keeps a place")
        #expect(TerminalSizeSharing.moved(["mac", "device:A"], at: 0, by: 1) == ["device:A", "mac"])
        #expect(TerminalSizeSharing.moved(["mac", "device:A"], at: 0, by: -1) == ["mac", "device:A"], "unchanged at an end")
        #expect(!TerminalSizeSharing.isValidToken("device:"))
        #expect(!TerminalSizeSharing.isValidToken("device:a b"))
        #expect(TerminalSizeSharing.isValidToken("device:ABC_1.2:3-4"))
    }

    // MARK: Both entry points run one action

    /// The chip's click and the tab's right-click row run `terminal.connectedDevices` on the same
    /// tab, so they open the same popover (``TerminalLinkSizing/toggleConnectedDevices(over:settings:takeOver:)``) over the
    /// same state.
    @Test func theChipRunsTheTabMenusAction() {
        let registry = ActionRegistry()
        var runs: [ActionInvocation] = []
        registry.register(Action(id: ConnectedDevicesAction.action, title: "Connected Devices…", invoke: { runs.append($0) }, handler: {}))
        let host = TerminalHostView()
        ConnectedDevicesAction.offer(on: host, tab: "tab_1", registry: registry)
        host.showSizedFor(TerminalSizedFor(deviceName: "Maya's iPhone", deviceKind: "iphone", sameDevice: false,
                                           grid: TerminalGridSize(columns: 50, rows: 20), symbol: "iphone"))
        host.pressSizedForChip()
        #expect(runs.map(\.target) == [ActionTargetRef(kind: .tab, id: "tab_1")])
        #expect(runs.first?.origin == .user)
    }

    /// The tab's right-click shows Connected Devices… only while another view shows its terminal,
    /// on one tab: not on a terminal only this view shows, a tab with no terminal (a browser tab),
    /// or a menu that acts on several selected tabs.
    @Test func theTabMenuShowsTheRowOnlyWhileShared() {
        let one = ActionInvocation(target: ActionTargetRef(kind: .tab, id: "tab_1"))
        let several = ActionInvocation(target: ActionTargetRef(kind: .tab, id: "tab_1"), arguments: ActionInvocation.tabSelectionArguments)
        let shared = TerminalSharingMap.sharing(Self.state, participant: "v1")
        let alone = TerminalSharingMap.sharing(TerminalSizeState(generation: 1, cols: 100, rows: 20, owners: ["v1"],
                                                                 policy: TerminalSizePolicy(mode: "smallest"), reason: "smallest",
                                                                 participants: [Self.state.participants[0]]), participant: "v1")
        #expect(!ConnectedDevicesAction.hidesRow(one, sharing: shared))
        #expect(ConnectedDevicesAction.hidesRow(one, sharing: alone))
        #expect(ConnectedDevicesAction.hidesRow(one, sharing: nil), "a tab with no terminal view is not shared")
        #expect(ConnectedDevicesAction.hidesRow(several, sharing: shared))
    }

    /// The app binds the row's visibility: the fixture's terminal tab has no terminal view, so its
    /// right-click leaves the row out while the palette keeps the action.
    @Test func theAppLeavesTheRowOutOfAnUnsharedTabsMenu() {
        let f = CopyAgentIdentifierTests.fixture()
        // Until the app-ffi re-pin carries the row (tests/awaiting-repin/actions/terminal.connectedDevices).
        guard f.services.registry.descriptor(for: ConnectedDevicesAction.action) != nil else { return }
        #expect(f.services.registry.action(for: ConnectedDevicesAction.action)?.targetHidden != nil)
        #expect(!CopyAgentIdentifierTests.runs(CopyAgentIdentifierTests.tabMenu(f.terminal, f.services)).contains(ConnectedDevicesAction.action))
    }

    // MARK: The popover's controls

    private static func view(mode: String = "smallest", order: [String] = []) -> TerminalConnectedDevicesView {
        let view = TerminalConnectedDevicesView()
        let modes = [("smallest", "Fit the Smallest Viewer"), ("mac", "Prefer This Mac"), ("latest", "Prefer the Active Device"),
                     ("priority", "Priority Order")].map { TerminalConnectedDevicesView.Mode(value: $0.0, title: $0.1) }
        view.show(.init(sharing: TerminalSharingMap.sharing(state, participant: "v1"), modes: modes, mode: mode, order: order))
        return view
    }

    private static func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }

    private static func control(_ id: String, in view: NSView) -> NSButton? {
        all(view).compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == id }
    }

    @Test func pickingAModeWritesIt() throws {
        let view = Self.view()
        var writes: [(String, [String]?)] = []
        view.onSetMode = { writes.append(($0, $1)) }
        try #require(Self.control("devices.mode.smallest", in: view)).performClick(nil)
        #expect(writes.isEmpty, "the mode in use writes nothing")
        try #require(Self.control("devices.mode.mac", in: view)).performClick(nil)
        try #require(Self.control("devices.mode.priority", in: view)).performClick(nil)
        #expect(writes.count == 2)
        #expect(writes.first?.0 == "mac" && writes.first?.1 == nil)
        #expect(writes.last?.0 == "priority" && writes.last?.1 == ["mac", "device:PHONE-1"],
                "entering Priority Order with no order ranks every device in sight")
    }

    @Test func priorityOrderMovesRows() throws {
        let view = Self.view(mode: "priority", order: ["mac", "device:PHONE-1"])
        var orders: [[String]] = []
        view.onSetOrder = { orders.append($0) }
        let rows = Self.all(view).filter { $0.accessibilityIdentifier().hasPrefix("devices.order.") }
        #expect(rows.count == 2)
        let down = try #require(Self.all(rows[0]).compactMap { $0 as? NSButton }.last)
        down.performClick(nil)
        #expect(orders == [["device:PHONE-1", "mac"]])
        let up = try #require(Self.all(rows[0]).compactMap { $0 as? NSButton }.first)
        #expect(!up.isEnabled, "the first row cannot move up")
    }

    @Test func takeOverShowsWhileAnotherViewSetsTheGrid() throws {
        let view = Self.view()
        var tookOver: [Bool] = []
        view.onTakeOver = { tookOver.append($0) }
        try #require(Self.control("devices.takeOver", in: view)).performClick(nil)
        #expect(tookOver == [true], "under smallest Take over sets last active first")
        let alone = TerminalConnectedDevicesView()
        alone.show(.init(sharing: nil, modes: [], mode: "smallest", order: []))
        #expect(Self.control("devices.takeOver", in: alone) == nil)
    }
}
