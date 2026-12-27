import AppKit
import CmuxNextBridge
@testable import CmuxNextCloudUI
import Foundation
import Testing

/// What the Cloud v1 pane took over from classic cmux's Cloud sidebar: its header, section, row buttons, menus and order.
@MainActor @Suite struct ClassicCloudClassicPaneTests {
    private func host(_ edit: (inout ClassicCloudController.Host) -> Void = { _ in }) -> ClassicCloudController.Host {
        var host = ClassicCloudController.Host(window: { nil }, currentMachine: { nil }, show: { _ in }, createWorkspace: { _ in "" }, errorText: { "\($0)" }, nextCloudOpen: { false })
        edit(&host)
        return host
    }

    private func pane() -> ClassicCloudPaneView { ClassicCloudPaneView(controller: ClassicCloudController(inventory: CloudClassicAppWiring(), host: host())) }

    private func views(in view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views(in:)) }

    private func view(_ id: String, in root: NSView) throws -> NSView {
        try #require(views(in: root).first { $0.accessibilityIdentifier() == "cmux.classicCloud.\(id)" })
    }

    private func press(_ id: String, in root: NSView) throws { (try view(id, in: root) as? NSButton)?.performClick(nil) }

    private func titles(_ menu: NSMenu) -> [String] { menu.items.map { $0.isSeparatorItem ? "-" : $0.title } }

    private let machine = ClassicCloudMachineRow.Machine(id: "a", name: "build box", state: .connected, workspaces: [
        .init(id: "w1", name: "main", tabs: [.init(id: "t1", name: "zsh")], isOpen: true, isCurrent: true)])

    @Test func selectionFollowsIDsAcrossReusedRowsWithIdenticalNames() throws {
        let pane = pane()
        var box = machine
        box.workspaces[0].tabs.append(.init(id: "t2", name: "zsh"))
        box.workspaces[0].currentTab = "t2"
        box.workspaces.append(.init(id: "w2", name: "main"))
        pane.render(.init(machines: [box]))
        func selected(_ id: String) throws -> Bool {
            let button = try #require(try view(id, in: pane) as? ClassicCloudPressButton)
            return button.isSelected
        }
        #expect(try selected("workspace.w1"))
        #expect(try !selected("workspace.w2"))
        #expect(try !selected("tabRow.t1"))
        #expect(try selected("tabRow.t2"))
        box.workspaces[0].isCurrent = false
        box.workspaces[0].currentTab = nil
        box.workspaces[1].isCurrent = true
        pane.render(.init(machines: [box]))
        #expect(try !selected("workspace.w1"))
        #expect(try selected("workspace.w2"))
        #expect(try !selected("tabRow.t2"))
    }

    @Test func theSectionFoldsItsMachines() throws {
        let pane = pane()
        pane.render(.init(machines: [machine], count: "1/10"))
        #expect(try !view("machine.a", in: pane).isHiddenOrHasHiddenAncestor)
        try press("section", in: pane)
        #expect(!views(in: pane).contains { $0.accessibilityIdentifier() == "cmux.classicCloud.machine.a" })
        try press("section", in: pane)
        #expect(try !view("machine.a", in: pane).isHiddenOrHasHiddenAncestor)
    }

    /// A Classic daemon keeps no browser tabs: the pages the window opened in its panes were missing from the tree.
    @Test func theTreeListsTheWindowsOwnPages() throws {
        let tabs = ClassicCloudPaneView.tabs([], name: { _ in "" }, windowTabs: [.init(id: "local-browser:1", name: "Docs"), .init(id: "local-browser:2", name: "")])
        #expect(tabs.map(\.name) == ["Docs", ClassicCloudStrings.browser] && tabs.allSatisfy { $0.isBrowser && $0.isWindowOwn })
        let own = ClassicCloudMachineRow.Machine(id: "a", name: "build box", state: .connected, workspaces: [
            .init(id: "w1", name: "main", tabs: [.init(id: "t1", name: "zsh")] + tabs, isOpen: true)])
        let row = ClassicCloudMachineRow(machine: own) { _, _ in }
        // The machine has no name to change for it.
        #expect(titles(row.tabMenu("t1")).contains(ClassicCloudStrings.renameMenu))
        #expect(!titles(row.tabMenu("local-browser:1")).contains(ClassicCloudStrings.renameMenu))
        #expect(titles(row.tabMenu("local-browser:1")).contains(ClassicCloudStrings.closeTab))
    }

    /// A page is listed under its title, and closing it works while its workspace is not on screen.
    @Test func aWindowsOwnPageIsNamedAndCloses() {
        let store = LocalBrowserTabs(), tab = LocalBrowserTab.make(url: URL(string: "http://docs.test/a"))
        store["p1"] = [tab]
        var title: String?, released: [String] = []
        let own = ClassicCloudWindowTabs(tabs: store, page: { _ in (title, nil) }, pane: { _, _ in nil }, reveal: { _, _ in }, closeMounted: { _, _ in false }, release: { released.append($0) })
        #expect(own.listed(in: "p1").map(\.name) == ["docs.test"])
        title = "Docs"
        #expect(own.listed(in: "p1").map(\.name) == ["Docs"])
        #expect(!own.close("t1", on: "a")) // the machine's own tab is not the window's
        #expect(own.close(tab.id, on: "a") && store["p1"].isEmpty && released == [tab.id])
    }

    /// Clicking the pane makes its dock the window's content; a page still opens in the workspace beside it.
    @Test func aPageOpensBesideTheDockThatWasClicked() {
        #expect(ClassicCloudWindowTabs.stage("work", of: ["dock", "work"], shown: "dock") { $0 } == "work")
        #expect(ClassicCloudWindowTabs.stage(nil, of: ["work", "old"], shown: "work") { $0 } == "work")
    }

    /// Usage and gauges are worded once per reading, and again in the language the person switches to.
    @Test func wordsAreKeptUntilTheReadingOrLanguageChanges() throws {
        let wording = ClassicCloudWording<Int, String>(), english = Bundle.main, japanese = Bundle(for: NSView.self)
        var made = 0
        let words: (Int, Bundle) -> String = { reading, bundle in wording.words(of: reading, in: bundle) { made += 1; return "\($0)" } }
        try #require(english !== japanese)
        #expect(words(1, english) == "1" && words(1, english) == "1" && made == 1)
        #expect(words(2, english) == "2" && made == 2)
        #expect(words(2, japanese) == "2" && made == 3)
    }

    /// A link that takes a while never replaces what the person copied meanwhile.
    @Test func aLateLinkLeavesANewerCopyAlone() async throws {
        var copies = 0, copied: [String] = []
        try await ClassicCloudController.deliver(unlessChanged: { copies }, { "link" }) { copied.append($0) }
        #expect(copied == ["link"])
        try await ClassicCloudController.deliver(unlessChanged: { copies }, {
            copies += 1
            return "late"
        }) { copied.append($0) }
        #expect(copied == ["link"])
    }

    /// Classic wraps the guidance under a tab; the row list cut it short.
    @Test func aSentenceUnderATabWraps() throws {
        let list = ClassicCloudRowList()
        list.show([.init(id: "help", title: ClassicCloudStrings.noPortsHelp, indent: 40, isPressable: false), .init(id: "p", title: ClassicCloudStrings.noPortsHelp, indent: 40)])
        list.translatesAutoresizingMaskIntoConstraints = false
        list.widthAnchor.constraint(equalToConstant: 200).isActive = true
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 300))
        host.addSubview(list)
        list.topAnchor.constraint(equalTo: host.topAnchor).isActive = true
        for _ in 0..<2 { host.layoutSubtreeIfNeeded() }
        let heights = list.arrangedSubviews.map(\.frame.height)
        #expect(heights.first ?? 0 > ClassicCloudRowList.rowHeight * 1.2)
        #expect(heights.last == ClassicCloudRowList.rowHeight)
    }

    @Test func aPlaceholderStandsWhereThereIsNoList() {
        typealias Content = ClassicCloudPaneView.Content
        #expect(Content(isEntitled: false).placeholder?.button == ClassicCloudStrings.viewPlans)
        #expect(Content(load: .loading).placeholder?.symbol == "")
        #expect(Content(load: .failed("offline")).placeholder?.detail == "offline")
        #expect(Content(plan: "10").placeholder?.note == "10")
        #expect(Content(machines: [machine]).placeholder == nil)
        #expect(Content(machines: [machine], team: .init(name: "x", isSwitching: true)).placeholder?.title == ClassicCloudStrings.switchingTeams)
        // A failed read keeps the machines it had, and says so above them.
        #expect(Content(load: .failed("offline"), machines: [machine]).notice == "offline")
        #expect(Content(load: .failed("offline")).notice.isEmpty)
    }

    @Test func aDismissedNoticeStaysAwayUntilTheReasonChanges() throws {
        let bar = ClassicCloudNoticeBar()
        bar.show("offline")
        #expect(!bar.isHidden)
        views(in: bar).compactMap { $0 as? ClassicCloudPressButton }.last?.performClick(nil)
        #expect(bar.isHidden)
        bar.show("offline")
        #expect(bar.isHidden)
        bar.show("")
        bar.show("offline")
        #expect(!bar.isHidden)
    }

    @Test func aWorkspaceAndItsTabsOfferClassicsButtonsAndMenus() {
        var sent: [ClassicCloudMachineRow.Action] = []
        let row = ClassicCloudMachineRow(machine: machine) { action, _ in sent.append(action) }
        let items = ClassicCloudMachineRow.items(machine)
        #expect(items.map { $0.buttons.map(\.id) } == [[], ["new-terminal", "close"], ["close"]])
        #expect(items.map(\.isDraggable) == [false, false, true])
        for button in views(in: row) where button.accessibilityIdentifier().hasPrefix("cmux.classicCloud.row.") { (button as? NSButton)?.performClick(nil) }
        #expect(sent == [.newTerminalIn("w1"), .perform("closeWorkspace", .workspace("w1")), .perform("closeTab", .tab("t1"))])
        #expect(titles(row.workspaceMenu("w1")) == [ClassicCloudStrings.openWorkspace, ClassicCloudStrings.newTerminalHere, "-", ClassicCloudStrings.renameMenu,
                                                    ClassicCloudStrings.copyWorkspaceID, "-", ClassicCloudStrings.closeWorkspace])
        #expect(titles(row.tabMenu("t1")) == [ClassicCloudStrings.open, "-", ClassicCloudStrings.copySurfaceID, "-", ClassicCloudStrings.renameMenu, ClassicCloudStrings.closeTab])
        #expect(titles(row.displayMenu(2)) == [ClassicCloudStrings.open, ClassicCloudStrings.openInNewTab, ClassicCloudStrings.openInNewPane, "-", ClassicCloudStrings.copyLink])
        #expect(titles(row.portMenu(3000)).prefix(3) == [ClassicCloudStrings.open, ClassicCloudStrings.openInNewTab, ClassicCloudStrings.openInNewPane])
    }

    @Test func aDraggedMachineLandsAmongItsOwnKind() {
        var order = ClassicCloudMachineOrder(pinned: ["p"])
        let shown = ["p", "a", "b", "c"]
        order.place("c", before: 1, in: shown)
        #expect(order.ids == ["p", "c", "a", "b"])
        order.place("a", before: 0, in: shown)
        #expect(order.ids == ["p", "a", "b", "c"])
        order.place("a", before: 4, in: shown)
        #expect(order.ids == ["p", "b", "c", "a"])
        order.place("p", before: 3, in: shown)
        #expect(order.ids == shown)
        #expect(ClassicCloudMachineColumn.gap(at: 30, middles: [10, 40, 70]) == 1)
        #expect(ClassicCloudMachineColumn.gap(at: 90, middles: [10, 40, 70]) == 3)
    }

    @Test func aFailedCreateOffersClassicsMenu() {
        var sent: [ClassicCloudCreateRow.Action] = []
        let row = ClassicCloudCreateRow(create: .init(id: "c", name: "new box", failure: nil)) { action, _ in sent.append(action) }
        #expect(titles(row.contextMenu()) == [ClassicCloudStrings.cancelCreate, ClassicCloudStrings.refresh])
        row.update(.init(id: "c", name: "new box", failure: "No capacity\ntrace"))
        let menu = row.contextMenu()
        for index in menu.items.indices { menu.performActionForItem(at: index) }
        #expect(sent == [.retry, .showError, .copyError, .refresh, .dismiss])
    }

    @Test func aMachinesUsageAndAuthorAreRead() throws {
        let listing = try JSONDecoder().decode(CloudClassicVMs.Listing.self, from: Data(#"""
        {"machines":[{"id":"vm_a","name":"a","status":"running","stage":"ready","image":"noble","createdBy":{"displayName":"Ada"},"createdAt":1766700000000}]}
        """#.utf8))
        let details = try #require(listing.machines.first?.details)
        #expect(details.image == "noble")
        #expect(details.facts(id: "vm_a").hasPrefix("vm_a · \(ClassicCloudStrings.kindTerminal) · \(ClassicCloudStrings.createdBy("Ada")) · "))
        let usage = ClassicCloudUsage(periodDays: 30, machines: [.init(id: "vm_a", totalTokens: 0, apiEquivalentUsd: 0)])
        #expect(usage.lines["vm_a"] != nil)
        #expect(usage.lines["vm_b"] == nil)
    }

    @Test func anInviteKeepsTheAddressesItCouldNotAsk() {
        var invite = ClassicCloudInvite(text: "a@x.io, b@x.io; A@x.io")
        #expect(invite.emails == ["a@x.io", "b@x.io"])
        #expect(invite.canSend)
        invite.sent(failed: ["B@x.io"])
        #expect(invite.text == "b@x.io")
        #expect(invite.note?.warns == true)
        invite.seats = .init(canInvite: true, limit: 2, open: 0)
        #expect(!invite.canSend)
        invite.status = .none
        #expect(invite.note?.text == ClassicCloudStrings.inviteSeatsFull)
        invite.seats = .init(canInvite: false)
        #expect(!invite.canSend)
    }
}
