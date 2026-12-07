import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
@testable import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDesign
import Foundation
import CmuxNextDesignTestSupport
import Testing

/// Lucas 2026-12-05: "for compact, cmd L inside a chat should take you to the omnibar". With the address field in the
/// tab row (`OmnibarPlacement.compact`) a tab with no field of its own (a chat, a terminal) shows the pane's own field
/// there. Focus Location Bar passed it by: in a chat the composer took the keyboard, in a terminal a New Tab page
/// opened. The pane's own field takes it while it shows. Runs the app against a same-tree cmux-tui daemon.
@MainActor @Suite(.designSettingsHeld, .serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct FocusLocationInThePanesOwnFieldTests {
    @Test func focusLocationFocusesThePanesOwnFieldOfATerminalAndOfAChat() async throws {
        try await PinnedPageTests.withApp { services, connection in
            DesignSettings.shared.browserAddressBarLayout = .compact
            defer { DesignSettings.shared.browserAddressBarLayout = .separate }
            let store = services.daemon.store
            let model = try #require(store.workspaces.first?.screens.first?.panes.first)
            let pane = try #require(services.paneController(for: model))
            let terminal = try #require(model.tabs.first?.surface)
            let ownField = { () -> NewTabOmnibarRow? in
                pane.view.needsLayout = true
                pane.view.layoutSubtreeIfNeeded()
                return pane.view.rowField.shownOwnRow as? NewTabOmnibarRow
            }
            let tabs = { pane.pane.tabs.map { "\($0.kind) \($0.id)" }.joined(separator: ", ") }

            // A terminal tab: the pane's own field shows in its tab row.
            try await PinnedPageTests.until({ ownField() != nil }, report: { "setup: no own field in a terminal's tab row: \(tabs())" })
            let count = pane.pane.tabs.count
            pane.focusLocation(ActionInvocation(origin: .user))
            #expect(ownField()?.chrome.addressBar.isEditing == true, "Cmd-L in a terminal passed the pane's own field by")
            await NewTabPageAtItsFrameTests.frame(services)
            #expect(pane.pane.tabs.count == count, "Cmd-L in a terminal opened a tab: \(tabs())")
            pane.view.window?.makeFirstResponder(nil)
            try await PinnedPageTests.until({ ownField()?.chrome.addressBar.isEditing != true }, report: { "setup: the field kept the keyboard" })

            // An agent chat alone in the pane: the report.
            let record = AgentSessionRef(host: AgentSessionRef.host(installID: "cn-focus-location-own-field"), hostName: "This Mac",
                                         session: "chat-focus-location-own-field", harness: "claude")
            let chat = try await connection.request(NewConversationTabRequest(agentSession: record, pane: model.handle))
            try await PinnedPageTests.until({ pane.pane.tabs.contains { $0.surface == chat.surface } })
            try await connection.closeTab(terminal)
            try await PinnedPageTests.until({ pane.pane.tabs.count == 1 && pane.pane.tabs.first?.surface == chat.surface })
            try await PinnedPageTests.until({ ownField() != nil }, report: { "setup: no own field in a chat's tab row: \(tabs())" })
            pane.focusLocation(ActionInvocation(origin: .user))
            #expect(ownField()?.chrome.addressBar.isEditing == true, "Cmd-L in a chat passed the pane's own field by")
            await NewTabPageAtItsFrameTests.frame(services)
            #expect(pane.pane.tabs.count == 1, "Cmd-L in a chat opened a tab: \(tabs())")
        }
    }
}
