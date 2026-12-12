import CmuxNextActions
import CmuxNextDaemon
import CmuxNextDaemonService
import Testing

/// cmux#76980: Cmd-D in an SSH workspace whose host had every pseudo-terminal in use (macOS `kern.tty.ptmx_max`,
/// held by long-running processes there) said only "Split Right did not apply." The daemon's reason, "open a PTY:
/// ... (527 PTYs open of 511)", now reaches the person in their words.
struct OutOfTerminalsNoticeTests {
    static let ptyExhausted = DaemonError.command(
        cmd: "split-pane", message: "open a PTY: Device not configured (os error 6), 11 tries (527 PTYs open of 511)",
        code: "operation.failed")

    @Test func aSplitOnAMachineOutOfTerminalsSaysWhy() {
        #expect(Self.ptyExhausted.isOutOfTerminals)
        let failure = ActionWorkFailure("split-pane", Self.ptyExhausted)
        #expect(failure.notice(title: "Split Right") == "Split Right did not apply: \(RefusalStrings.outOfTerminals)")
        #expect(RefusalStrings.describe(Self.ptyExhausted) == RefusalStrings.outOfTerminals)
    }

    @Test func otherRefusalsAreNotOutOfTerminals() {
        #expect(!DaemonError.command(cmd: "split-pane", message: "pane not found", code: "not_found").isOutOfTerminals)
        #expect(!DaemonError.command(cmd: "new-tab", message: "open a file: Permission denied", code: "operation.failed").isOutOfTerminals)
    }
}
