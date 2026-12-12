@testable import CmuxNextControl
import Darwin
import Testing

@Suite struct ControlPeerAncestryTests {
    @Test func trustedExecutableMustBeAnAncestorRatherThanThePeerItself() {
        let trusted = "/Applications/cmux.app/Contents/Resources/bin/cmux"
        let processes: [pid_t: (parent: pid_t, executable: String?)] = [
            40: (1, trusted),
            41: (40, "/bin/zsh"),
        ]
        let ancestry = ControlPeerAncestry { processes[$0] }

        #expect(!ancestry.isInside(40, ancestor: 999, executables: [trusted]))
        #expect(ancestry.isInside(41, ancestor: 999, executables: [trusted]))
        #expect(ancestry.isInside(40, ancestor: 40, executables: []))
    }

    /// The app (100) runs a remote-layer helper (50), another program shown in a pane, which starts a child (51) and,
    /// through cmux's own CLI (52), a grandchild (53). A terminal shell (61) descends from a terminal host (60) that
    /// runs the CLI too, and the app's own child (70) is cmux's.
    static let cli = "/Applications/cmux.app/Contents/Resources/bin/cmux"
    static let processes: [pid_t: (parent: pid_t, executable: String?)] = [
        100: (1, "/Applications/cmux.app/Contents/MacOS/cmux"),
        50: (100, "/Users/person/bin/helper"),
        51: (50, "/bin/sh"),
        52: (50, cli),
        53: (52, "/bin/sh"),
        60: (1, cli),
        61: (60, "/bin/zsh"),
        70: (100, "/usr/bin/git"),
    ]
    static let ancestry = ControlPeerAncestry { processes[$0] }

    static func admits(_ pid: pid_t, untrusted: Set<pid_t>) -> Bool {
        ancestry.isInside(pid, ancestor: 100, executables: [cli], untrusted: untrusted)
    }

    @Test func aRunningHelperIsRefusedThoughTheAppStartedIt() {
        #expect(Self.admits(50, untrusted: []))
        #expect(!Self.admits(50, untrusted: [50]))
    }

    @Test func whatAHelperStartsIsRefusedEvenThroughCmuxsCLI() {
        #expect(!Self.admits(51, untrusted: [50]))
        #expect(!Self.admits(52, untrusted: [50]))
        // Its parent runs the CLI, which alone would admit it; the walk goes on to the helper.
        #expect(Self.admits(53, untrusted: []))
        #expect(!Self.admits(53, untrusted: [50]))
    }

    @Test func aTerminalShellAndTheAppsOwnChildrenAreStillAdmitted() {
        #expect(Self.admits(61, untrusted: [50]))
        #expect(Self.admits(70, untrusted: [50]))
        #expect(Self.admits(100, untrusted: [50]))
        // Not inside cmux, helper or not: the CLI's own process, or one with no trusted ancestor.
        #expect(!Self.admits(60, untrusted: [50]))
        #expect(!Self.admits(1, untrusted: [50]))
    }

    /// A helper's pid is untrusted only while the helper runs: the provider drops it once the helper's exit is
    /// reaped, and the system may give the pid to a terminal's next process.
    @Test func aHelpersPidIsNotRefusedAfterTheHelperExits() {
        let reused = ControlPeerAncestry { pid in
            // The helper's pid, now a terminal's shell.
            if pid == 50 { return (parent: 60, executable: "/bin/zsh") }
            return Self.processes[pid]
        }
        #expect(!reused.isInside(50, ancestor: 100, executables: [Self.cli], untrusted: [50]))
        #expect(reused.isInside(50, ancestor: 100, executables: [Self.cli], untrusted: []))
    }
}
