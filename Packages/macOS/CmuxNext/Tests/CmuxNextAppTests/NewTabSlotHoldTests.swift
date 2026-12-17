@testable import CmuxNextApp
import CmuxNextDaemon
import Foundation
import Testing

/// Switch to Chat on a terminal the person started the agent in: the chat's tab takes the terminal's cell, and the
/// terminal closes only seconds later, once the chat took its agent over. The open kept the terminal out of the strip
/// for its usual 2 s only, so the terminal came back beside the chat until it closed. A held open keeps it out until it
/// closes; a released one (the take over was refused) shows it again at once.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct NewTabSlotHoldTests {
    @Test func aReleasedHoldEndsTheOpenThatReplacesATab() async throws {
        try await PasswordManagerRouteTests.withApp { services, connection in
            let window = try #require(services.windows.active)
            let pane = try #require(window.focusedPane)
            if pane.pane.tabs.count < 2 {
                let other = try await connection.newTab(in: pane.pane.handle).surface
                try await PasswordManagerRouteTests.until { services.daemon.store.tab(surface: other) != nil && pane.orderedIDs.count >= 2 }
            }
            let old = try #require(pane.pane.tabs.first).id
            let hold = NewTabSlot.Hold(limit: .seconds(60))
            let placed = NewTabSlot.placing(replacing: old, onMachine: pane.daemon.machineID, services: services, hold: hold,
                                            then: nil as (@MainActor (String) -> Void)?)
            #expect(placed != nil)
            try #require(NewTabSuccession.isOpen(in: pane.pane), "no open began; nothing was proven")
            hold.release()
            #expect(!NewTabSuccession.isOpen(in: pane.pane), "the terminal stays hidden after the take over was refused")
            hold.release() // a second release changes nothing
            #expect(pane.orderedIDs.contains { $0.rawValue == old })
        }
    }
}
