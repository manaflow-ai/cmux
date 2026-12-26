import AppKit
@testable import CmuxNextCloudUI
import Testing

/// The Cloud v1 pane draws from value snapshots, in AppKit.
@MainActor @Suite struct ClassicCloudPaneViewTests {
    private func pane() -> ClassicCloudPaneView {
        ClassicCloudPaneView(controller: ClassicCloudController(inventory: CloudClassicAppWiring(), host: .init(
            window: { nil }, currentMachine: { nil }, show: { _ in }, createWorkspace: { _ in "" }, errorText: { "\($0)" }, nextCloudOpen: { false })))
    }

    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }

    private func shown(_ prefix: String, in view: NSView) -> [String] {
        views(in: view).filter { !$0.isHiddenOrHasHiddenAncestor }.map { $0.accessibilityIdentifier() }.filter { $0.hasPrefix(prefix) }
    }

    private func press(_ id: String, in view: NSView) {
        for button in views(in: view) where button.accessibilityIdentifier() == "cmux.classicCloud.\(id)" { (button as? NSButton)?.performClick(nil) }
    }

    private let machines: [ClassicCloudMachineRow.Machine] = [
        .init(id: "a", name: "build box", state: .connected, workspaces: [.init(id: "w1", name: "main"), .init(id: "w2", name: "docs")]),
        .init(id: "b", name: "gpu", state: .paused, workspaces: []),
    ]

    @Test func listsMachinesWithTheirWorkspacesInOrder() {
        let pane = pane()
        pane.render(.init(machines: machines))
        #expect(shown("cmux.classicCloud.machine.", in: pane) == ["cmux.classicCloud.machine.a", "cmux.classicCloud.machine.b"])
        #expect(shown("cmux.classicCloud.workspace.", in: pane) == ["cmux.classicCloud.workspace.w1", "cmux.classicCloud.workspace.w2"])
        pane.render(.init(machines: [machines[1]]))
        #expect(shown("cmux.classicCloud.machine.", in: pane) == ["cmux.classicCloud.machine.b"])
        pane.render(.init(isEntitled: false, machines: machines))
        #expect(shown("cmux.classicCloud.machine.", in: pane).isEmpty)
    }

    @Test func aRowSendsItsActions() throws {
        var sent: [ClassicCloudMachineRow.Action] = []
        let row = ClassicCloudMachineRow(machine: machines[0]) { action, id in
            #expect(id == "a")
            sent.append(action)
        }
        for id in ["machine.a", "workspace.w2"] {
            let button = try #require(views(in: row).first { $0.accessibilityIdentifier() == "cmux.classicCloud.\(id)" } as? NSButton)
            button.performClick(nil)
        }
        #expect(sent == [.fold, .show("w2")])
        sent = []
        let menu = row.contextMenu()
        for index in menu.items.indices where !menu.items[index].isSeparatorItem { menu.performActionForItem(at: index) }
        #expect(sent == [.pin(true), .newTerminal, .newWorkspace, .fullClient, .network, .refresh, .rename, .pause, .status, .checkpoint, .fork, .delete])
    }

    /// What Classic says the machine can do decides the rest of the menu.
    @Test func aCapableDesktopHasClassicsWholeMenu() throws {
        var machine = machines[0]
        machine.details = .init(kind: "desktop", address: .init(ipv4: "10.40.0.10"), capabilities: .init(snapshot: true, fork: true, restart: true, sizing: true),
                                agentUpdates: "latest", resources: .init(vcpus: 4, memoryMb: 8192, diskMb: 32 * 1024))
        machine.limits.maxVcpus = 8
        machine.moves = (up: false, down: true)
        var sent: [ClassicCloudMachineRow.Action] = []
        let row = ClassicCloudMachineRow(machine: machine) { action, _ in sent.append(action) }
        let menu = row.contextMenu()
        for index in menu.items.indices where !menu.items[index].isSeparatorItem && menu.items[index].submenu == nil { menu.performActionForItem(at: index) }
        #expect(sent == [.pin(true), .move(1), .newTerminal, .newWorkspace, .desktop, .fullClient, .network, .keepAgentsUpdated(false), .refresh, .rename, .pause,
                         .restart, .copy("10.40.0.10"), .status, .checkpoint, .fork, .delete])
        let sizes = try #require(menu.items.first { $0.title == ClassicCloudStrings.resize }?.submenu)
        let cpus = try #require(sizes.items.first { $0.title == ClassicCloudStrings.increaseCPU }?.submenu)
        #expect(cpus.items.filter(\.isEnabled).map(\.title) == [ClassicCloudStrings.increaseToCPUs(8)])
    }

    @Test func aConnectedMachineListsItsPortsAndTerminals() {
        var machine = machines[0], sent: [ClassicCloudMachineRow.Action] = []
        machine.tabs = .init(open: .ports, ports: [3000, 5173], portsPhase: .read, terminals: [.init(id: "t1", name: "zsh", workspace: "main")])
        let row = ClassicCloudMachineRow(machine: machine) { action, _ in sent.append(action) }
        #expect(shown("cmux.classicCloud.port.", in: row) == ["cmux.classicCloud.port.3000", "cmux.classicCloud.port.5173"])
        for view in views(in: row) where view.accessibilityIdentifier() == "cmux.classicCloud.port.3000" { (view as? NSButton)?.performClick(nil) }
        machine.tabs.open = .terminals
        row.update(machine, isFolded: false)
        #expect(shown("cmux.classicCloud.port.", in: row).isEmpty)
        for view in views(in: row) where view.accessibilityIdentifier() == "cmux.classicCloud.terminal.t1" { (view as? NSButton)?.performClick(nil) }
        #expect(sent == [.openPort(3000), .showTab("t1")])
    }

    /// As in classic: workspaces are closed until their chevron is pressed, and then list their terminals and browsers.
    @Test func aWorkspaceOpensToWhatItHolds() {
        var machine = machines[0], sent: [ClassicCloudMachineRow.Action] = []
        machine.workspaces[0].tabs = [.init(id: "t1", name: "zsh"), .init(id: "t2", name: "docs", isBrowser: true)]
        let row = ClassicCloudMachineRow(machine: machine) { action, _ in sent.append(action) }
        #expect(shown("cmux.classicCloud.tabRow.", in: row).isEmpty)
        press("workspace.w1.toggle", in: row)
        machine.workspaces[0].isOpen = true
        row.update(machine, isFolded: false)
        #expect(shown("cmux.classicCloud.tabRow.", in: row) == ["cmux.classicCloud.tabRow.t1", "cmux.classicCloud.tabRow.t2"])
        press("tabRow.t2", in: row)
        press("new-workspace.a", in: row)
        #expect(sent == [.toggle("w1"), .showTab("t2"), .newWorkspace])
    }

    @Test func aDesktopMachineListsItsDisplays() {
        var machine = machines[0], sent: [ClassicCloudMachineRow.Action] = []
        machine.tabs = .init(open: .displays, displays: [1, 2], displaysPhase: .read, canStartDisplay: true)
        let row = ClassicCloudMachineRow(machine: machine) { action, _ in sent.append(action) }
        for id in ["display.1", "display.2", "new-display"] { press(id, in: row) }
        machine.tabs.open = .terminals
        row.update(machine, isFolded: false)
        press("new-terminal", in: row)
        #expect(sent == [.display(1), .display(2), .newDisplay, .newTerminal])
        // One display starts at a time.
        machine.tabs.open = .displays
        machine.tabs.isStartingDisplay = true
        row.update(machine, isFolded: false)
        #expect(shown("cmux.classicCloud.new-display", in: row).isEmpty)
    }

    /// A sleeping machine says so under its name, and that line wakes it; one on its way only says so.
    @Test func aMachineThatIsNotConnectedSaysWhyItListsNothing() {
        var machine = machines[1], sent: [ClassicCloudMachineRow.Action] = []
        let row = ClassicCloudMachineRow(machine: machine) { action, _ in sent.append(action) }
        press("state.b", in: row)
        machine.state = .connecting
        row.update(machine, isFolded: false)
        press("state.b", in: row)
        #expect(sent == [.open])
        #expect(shown("cmux.classicCloud.tab.", in: row).isEmpty)
    }

    @Test func aMachineOnItsWayIsListedAboveTheOthers() {
        let pane = pane()
        pane.render(.init(machines: machines, creates: [.init(id: "c", name: "new box", failure: nil)], count: "2/10", usage: "2 machines"))
        #expect(views(in: pane).contains { ($0 as? ClassicCloudCreateRow) != nil })
        #expect(views(in: pane).contains { ($0 as? NSTextField)?.stringValue == "2/10" })
        pane.render(.init(machines: machines))
        #expect(!views(in: pane).contains { ($0 as? ClassicCloudCreateRow) != nil })
    }

    @Test func aPausedMachineOffersResumeAndAFoldedOneHidesItsWorkspaces() {
        let row = ClassicCloudMachineRow(machine: machines[1]) { _, _ in }
        #expect(row.contextMenu().items.map(\.title).contains(ClassicCloudStrings.resume))
        row.update(machines[0], isFolded: true)
        #expect(shown("cmux.classicCloud.workspace.", in: row).isEmpty)
        row.update(machines[0], isFolded: false)
        #expect(shown("cmux.classicCloud.workspace.", in: row).count == 2)
    }
}
