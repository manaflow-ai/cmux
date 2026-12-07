import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextWakeups
import Foundation
import Testing

/// A new terminal tab's `new-tab` request must not wait for the main thread to finish the turn that shows its
/// stand-in. Measured 2026-12-07 on a 30-workspace session (the large-session check's tab content lane): the request
/// left 32 to 54 ms after the action, because its work was an ordinary main-actor task (it starts after the turn) and
/// read its target pane in one more main-actor hop; the shell's first prompt came at 101 to 125 ms, Ghostty's at 97.
/// The daemon starts the shell when the request arrives, so every millisecond before it is a millisecond of prompt.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct NewTerminalRequestLeavesInTurnTests {
    @Test func theRequestForADaemonPaneIsSentWhileTheMainThreadIsHeld() async throws {
        guard #available(macOS 26, *) else { return } // the task that starts in the caller's turn is macOS 26's
        try await PasswordManagerRouteTests.withApp { services, _ in
            let daemon = services.daemon
            let pane = try #require(daemon.store.panesByHandle.values.first { !ProvisionalPane.isStandIn($0.handle) },
                                    "the app's first workspace has a daemon pane")
            let trace = NewTerminalTrace.shared
            _ = trace.finish(timedOut: false) // a trace another test left armed
            try #require(trace.begin())
            trace.markAction()
            let pending = NewTerminalTabCommand(pane: pane.handle, options: SpawnOptions()).intendNow(on: daemon)
            // As `PaneController.newTerminalTabNow` starts its work: in this turn, to its first wait.
            let work = Task.immediate { try? await pending.send() }
            // The turn goes on without a suspension, as a key's turn that builds the stand-in's surface does. The
            // request is written by the connection, off the main thread: its mark must come while this thread is held.
            let held = ContinuousClock.now
            while ContinuousClock.now - held < .milliseconds(500) { usleep(2_000) } // the thread is held on purpose: no suspension
            let record = try #require(trace.finish(timedOut: false))
            let sent = record.milliseconds(.requestSent)
            #expect(sent != nil, "new-tab waited for the main thread: it was not sent in the 500 ms the turn was held")
            if let sent { #expect(sent < 500) }
            // The stand-in's tab is the daemon's once the reply lands; it is closed again.
            if let made = await work.value { _ = try? await daemon.connection?.closeTab(made.surface) }
        }
    }
}
