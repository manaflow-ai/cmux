import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
@testable import CmuxNextDaemonService
import CmuxNextTestSupport
import Testing

/// Where Share Chat with Guest and Invite People show for a tab: the palette, not the short tab menu.
@MainActor @Suite(.serialized, .closesItsWindows)
struct AgentShareTabMenuTests {
    static func runs(_ menu: NSMenu) -> [ActionID] {
        func all(_ items: [NSMenuItem]) -> [NSMenuItem] { items.flatMap { [$0] + ($0.submenu.map { all($0.items) } ?? []) } }
        return all(menu.items).compactMap { ActionRegistry.menuRun(of: $0)?.id }
    }

    static func tabMenu(_ tab: TabModel, _ services: AppServices) -> NSMenu {
        PaneController.tabMenu(tab.id, tab: tab, keepsTab: false, sameKind: .terminal, registry: services.registry)
    }

    /// The short tab menu leaves both to the palette and the CLI (the menu redesign, #76346).
    @Test func theTabMenuLeavesItToThePalette() throws {
        let f = AgentShareTests.fixture()
        for id in [AgentShareActions.share, AgentShareActions.invite] {
            #expect(!Self.runs(Self.tabMenu(f.chat, f.services)).contains(id), "\(id)")
            #expect(try #require(f.services.registry.descriptor(for: id)).isPaletteVisible, "\(id)")
        }
    }

    /// A menu that lists it shows it on a started chat only.
    @Test func itsRowShowsOnAStartedChatAndOnNoOtherTab() {
        let f = AgentShareTests.fixture()
        for id in [AgentShareActions.share, AgentShareActions.invite] {
            func shows(_ tab: TabModel) -> Bool {
                Self.runs(f.services.registry.makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: tab.id), entries: [.action(id)])).contains(id)
            }
            #expect(shows(f.chat), "\(id)")
            #expect(!shows(f.newChat), "\(id)")
            #expect(!shows(f.terminal), "\(id)")
        }
    }
}
