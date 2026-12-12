@testable import CmuxNextTerminal
import Testing

/// A program's OSC 52 write may replace the person's clipboard. A local
/// program follows the `clipboard-write` setting (silent on its default); a
/// program whose shell runs on another machine always asks, matching the
/// clipboard-read rule that a remote host never reads this Mac's clipboard
/// without an answer. The person's own copy always writes.
@Suite struct TerminalClipboardWriteDecisionTests {
    @Test func aLocalProgramWriteFollowsTheSetting() {
        #expect(TerminalClipboardRequests.writeDecision(
            userInitiated: false, requiresConfirmation: false, remoteHost: false) == .write)
        #expect(TerminalClipboardRequests.writeDecision(
            userInitiated: false, requiresConfirmation: true, remoteHost: false) == .confirm)
    }

    @Test func aRemoteProgramWriteAlwaysAsks() {
        #expect(TerminalClipboardRequests.writeDecision(
            userInitiated: false, requiresConfirmation: false, remoteHost: true) == .confirm)
        #expect(TerminalClipboardRequests.writeDecision(
            userInitiated: false, requiresConfirmation: true, remoteHost: true) == .confirm)
    }

    @Test func thePersonsOwnCopyAlwaysWrites() {
        #expect(TerminalClipboardRequests.writeDecision(
            userInitiated: true, requiresConfirmation: false, remoteHost: true) == .write)
        #expect(TerminalClipboardRequests.writeDecision(
            userInitiated: true, requiresConfirmation: true, remoteHost: true) == .write)
    }
}
