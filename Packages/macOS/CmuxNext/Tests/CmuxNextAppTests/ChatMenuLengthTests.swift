import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextDaemon
import Testing

/// The chat menu's length (Lawrence, 2026-10-01: long menus use submenus), counted where the
/// menu is built. Its catalog list has three Cloud rows (Move to Cloud, Bring Back Local, Move to
/// Another Machine) and the builder takes away the ones a chat does not offer
/// (`AgentTabs+Header`: ``CloudMove/hiddenMenuItems(_:)``, then
/// `contextMenuEntries(for: .agentChat, removing:)`), so no chat shows all three.
/// `ActionSurfaceParityTests.everyMenuKeepsAShortTopLevel` leaves this menu's count to this
/// suite. The hidden rows here come from that same function, for each kind of chat it tells apart.
@MainActor
@Suite struct ChatMenuLengthTests {
    /// 12 rows and the fork commands, as the catalog test had it for this menu.
    static let cap = 13
    static let machineHost = MachineRegistry.registryHostPrefix + "chat-menu-length"

    @Test func noKindOfChatHasAMenuLongerThanTheCap() throws {
        let catalog = ContextMenuCatalog.shared.entries(for: .agentChat)
        let rows = catalog.filter { if case .separator = $0 { false } else { true } }
        #expect(rows.count <= Self.cap, "the chat menu has \(rows.count) top-level rows")
    }
}
