import AppKit
import CmuxHomeCore
import CmuxNextAgentActivity
@testable import CmuxNextAgentLanes
import CmuxNextDesign
import CmuxNextIcons
@testable import CmuxNextApp
@testable import CmuxNextHome
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// The person, 2026-11-20 (msg 44729): "we need to redesign chief so we replace home with chief". David Beyer,
/// Nov 20: the Chief is a thread like the others ("threads should all be threads"), distinct in the sidebar.
///
/// The sidebar's top row that was Home is the Chief: its name, its status and its subagents under it.
/// Opening it shows the Chief's chat at the full width of the window: the conversation list is folded until the
/// person shows it (the chat's Chats button), so no list column sits beside the Chief by default.
@MainActor @Suite(.serialized, .closesItsWindows)
struct ChiefReplacesHomeTests {
    static let homeItem = LayoutItem(id: LayoutItemID("itm_home"), ref: SidebarLayoutDocument.homeRef)
    static let storeItem = LayoutItem(id: LayoutItemID("itm_app_store"), ref: .app("cmux/app-store"))

    static func layout(_ items: [LayoutItem]) -> SidebarLayoutDocument {
        SidebarLayoutDocument(sections: [LayoutSection(id: SidebarLayoutDocument.topSectionID, region: .top, look: .builtIn, items: items)])
    }

    /// The top row reads as the Chief: its name beside Home's house (not the Chief's picture), its status (no badge, cmux#65795),
    /// and the blue dot while another chat is unread.
    @Test func theTopRowIsTheChiefThread() throws {
        let shown = ChiefSidebar.shared.status
        defer { ChiefSidebar.shared.status = shown }
        ChiefSidebar.shared.status = ChiefSidebar.Status(activity: .waiting, badge: 2)
        let infos = SidebarBridge.itemInfo(for: SidebarLayoutDocument.defaults, registered: { _ in true }, homeUnread: 1)
        let row = try #require(infos[Self.homeItem.id], "the default layout has no top row for the Chief")
        #expect(row.title == SidebarBuiltIn.home.title && row.title != SidebarBuiltIn.chief.title,
                "the top row is named \(row.title), not Chief (Chief Activity is the other item, cmux#48416)")
        #expect(row.favicon == nil && row.symbol == "house" && row.icon == .home,
                "the top row draws \(row.symbol), not Home's house (Lucas 2026-11-23)")
        #expect(row.activity == .waiting, "the top row does not show that the Chief needs the person (\(row.activity))")
        #expect(row.badge == nil, "the top row counts subagents nobody can see under it (cmux#65795: \(String(describing: row.badge)))")
        #expect(row.unreadDot, "another unread chat no longer shows on the top row")
    }

    /// A renamed Chief reads its own name on the top row, as its chat header does; with no name, the localized "Chief".
    /// Spaces around a name go, and a blank one is no name. A long name is the row's to truncate, never cut here.
    @Test(arguments: [(nil, nil), ("   ", nil), ("Buji", "Buji"), ("  Buji  ", "Buji"),
                      ("Chief of Staff for the Platform and Infrastructure Teams", "Chief of Staff for the Platform and Infrastructure Teams")]
          as [(String?, String?)])
    func theTopRowReadsTheChiefsName(name: String?, expected: String?) throws {
        let shown = ChiefSidebar.shared.status
        defer { ChiefSidebar.shared.status = shown }
        ChiefSidebar.shared.status = ChiefSidebar.Status(name: name)
        let infos = SidebarBridge.itemInfo(for: SidebarLayoutDocument.defaults, registered: { _ in true })
        let row = try #require(infos[Self.homeItem.id], "the default layout has no top row for the Chief")
        let title = expected ?? SidebarBuiltIn.home.title
        #expect(ChiefSidebar.homeTitle(chiefName: name) == title)
        #expect(row.title == title, "a Chief named \(String(describing: name)) reads \(row.title) on the top row")
        #expect(row.icon == .home && row.symbol == "house", "a named Chief's row lost Home's house (\(row.symbol))")
        #expect(row.toolTip.hasPrefix(title), "the row's tooltip \(row.toolTip) does not name the Chief")
    }

    /// The top row follows the Chief's name live, through the App's own host (`SidebarSectionHandlers.chiefHost`): the
    /// name the chat header reads (`HomeService.chiefName(of:)`), so a rename shows at once, without a relaunch.
    @Test func theTopRowFollowsARenameLive() async throws {
        let services = ChiefSidebarUnreadTests.services()
        let home = services.home
        let chief = ChiefSidebarUnreadTests.follow(services)
        await RapidWorkspaceCreateTests.wait(within: .milliseconds(300)) { chief.status.name != nil }
        #expect(chief.status.name == nil, "a Chief with no name shows \(String(describing: chief.status.name))")
        home.chiefRenames.rename(ConversationID("chief"), to: "Buji", record: nil)
        await RapidWorkspaceCreateTests.wait(within: .seconds(5)) { chief.status.name == "Buji" }
        #expect(chief.status.name == home.chiefName(of: ConversationID("chief")), "the row's name is not the chat header's")
        #expect(ChiefSidebar.homeTitle(chiefName: chief.status.name) == "Buji")
        home.chiefRenames.rename(ConversationID("chief"), to: "Buji Two", record: nil)
        await RapidWorkspaceCreateTests.wait(within: .seconds(5)) { chief.status.name == "Buji Two" }
        #expect(chief.status.name == "Buji Two", "a second rename does not reach the row (\(String(describing: chief.status.name)))")
    }

    /// Lawrence 2026-11-23 (msg 48175): "get rid of the crown". With no picture, no Chief row draws the icon pack's
    /// `agent.chief` crown: the top row draws Home's house (#53281) and the Chief Activity item, placed in a section,
    /// draws the icon pack's sparkles glyph.
    @Test func theChiefRowsDrawNoCrown() throws {
        let activity = LayoutItem(id: LayoutItemID("itm_chief_activity"), ref: .builtIn(.chief))
        let infos = SidebarBridge.itemInfo(for: SidebarLayoutDocument.defaults, registered: { _ in true }, homeUnread: 0,
                                           listed: [activity])
        let top = try #require(infos[Self.homeItem.id], "the default layout has no top row for the Chief")
        let chief = try #require(infos[activity.id], "a placed Chief Activity item has no presentation")
        for (name, row) in [("the top row", top), ("Chief Activity", chief)] {
            #expect(row.icon != .agentChief, "\(name) draws the crown (\(String(describing: row.icon)))")
        }
        #expect(top.icon == .home && top.symbol == "house", "the top row draws \(String(describing: top.icon)) / \(top.symbol), not the house")
        #expect(chief.icon == .sparkles && chief.symbol == "sparkles",
                "Chief Activity draws \(String(describing: chief.icon)) / \(chief.symbol), not sparkles")
        #expect(IconPack.bundled.drawing(for: .sparkles) != nil, "the sparkles icon is missing from the icon pack")
    }

    /// The Chief's subagents draw as indented rows right under the Chief's top row, before the next item.
    @Test func theChiefsSubagentsDrawUnderTheTopRow() {
        let lanes = [ChiefSidebarItemTests.lane("optchat-sub-6b68ac4a-a2", .working, title: "Fix the build")]
        let rows = SidebarTransientItem.chiefSubagents(lanes: lanes, showsIdle: false)
        let model = SidebarModel()
        model.transientTopItems = rows
        let placed = model.placingTransientItems(in: Self.layout([Self.homeItem, Self.storeItem]).sections).flatMap(\.items).map(\.id.rawValue)
        #expect(placed == ["itm_home"] + rows.map(\.item.id.rawValue) + ["itm_app_store"], "placed: \(placed)")
    }

    /// Opening the Chief shows its chat at the full width: with several conversations, the list is folded until
    /// the person shows it, and the chat takes the whole page.
    @Test(arguments: [false, true])
    func theChiefChatFillsThePage(dark: Bool) throws {
        _ = NSApplication.shared
        let suite = "cmux.tests.chiefReplacesHome.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let list = HomeSidebarView(frame: NSRect(x: 0, y: 0, width: 320, height: 600))
        list.update(HomeLoneChiefRailTests.model(chiefs: 3))
        let split = HomeSidebarSplitView(sidebar: list, content: NSView(), widths: HomeSidebarWidth(defaults: defaults))
        split.windowKey = { "chief" }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        defer { window.close() }
        window.contentView = split
        split.layoutSubtreeIfNeeded()
        #expect(split.sidebarWidth == 0, "a \(split.sidebarWidth) pt conversation list sits beside the Chief by default")
        #expect(abs(split.transcriptWidth - 1100) < 1, "the Chief's chat is \(split.transcriptWidth) pt of a 1100 pt page")
    }

    /// Chats shows the list at its width beside the Chief and folds it again; the choice is kept on this Mac, so
    /// a new page opens the way the person left it, and the button is lit while the list shows.
    @Test func chatsShowsAndFoldsTheList() throws {
        _ = NSApplication.shared
        Motion.reduceMotionOverride = true
        defer { Motion.reduceMotionOverride = nil }
        let suite = "cmux.tests.chiefReplacesHome.chats.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        func page() -> (HomeSidebarSplitView, NSWindow) {
            let list = HomeSidebarView(frame: NSRect(x: 0, y: 0, width: 320, height: 600))
            list.update(HomeLoneChiefRailTests.model(chiefs: 3))
            let split = HomeSidebarSplitView(sidebar: list, content: NSView(), widths: HomeSidebarWidth(defaults: defaults))
            split.tunables = HomeMessagingTogglesTests.tunables(topLeftButtons: true)
            split.windowKey = { "chats" }
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 600), styleMask: [.borderless],
                                  backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = split
            split.layoutSubtreeIfNeeded()
            return (split, window)
        }
        let (split, window) = page()
        defer { window.close() }
        #expect(!split.showsList && !split.chatColumn.chats.isOn)
        split.chatColumn.chats.performClick(nil)
        #expect(split.showsList && split.chatColumn.chats.isOn, "Chats did not show the list")
        #expect(abs(split.sidebarWidth - HomeSidebarWidth.standard) < 1, "the shown list is \(split.sidebarWidth) pt")
        let (again, other) = page()
        defer { other.close() }
        #expect(again.showsList && abs(again.sidebarWidth - HomeSidebarWidth.standard) < 1, "a new page forgot the shown list")
        split.chatColumn.chats.performClick(nil)
        #expect(!split.showsList && split.sidebarWidth == 0, "Chats did not fold the list (\(split.sidebarWidth) pt)")
        #expect(abs(split.transcriptWidth - 1100) < 1)
    }

    /// A click on the top row (the Home item, app or built-in) opens the Chief's chat, as the Chief item does, and
    /// its menu has the subagent fold.
    @Test func theTopRowOpensTheChief() {
        #expect(ChiefSidebar.opensChief(SidebarLayoutDocument.homeRef))
        #expect(ChiefSidebar.opensChief(.builtIn(.home)))
        #expect(!ChiefSidebar.opensChief(.app("cmux/app-store")))
        #expect(SidebarBridge.builtInActions[.chief] == ChiefSidebar.openAction)
        #expect(SidebarTransientItem.chiefAnchors.contains(SidebarLayoutDocument.homeRef))
    }
}
