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
        #expect(sent == [.open, .show("w2")])
        sent = []
        let menu = row.contextMenu()
        for index in menu.items.indices where !menu.items[index].isSeparatorItem { menu.performActionForItem(at: index) }
        #expect(sent == [.newWorkspace, .pause, .rename, .delete])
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
