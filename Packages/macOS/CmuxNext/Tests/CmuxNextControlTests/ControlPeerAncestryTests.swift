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

    /// The automation mode admits any program of this user, but not a helper nor what it starts, even through cmux's
    /// own CLI (``ControlAuthorizer/isPeerAdmitted``).
    @Test func automationModeStillRefusesAHelperAndWhatItStarts() {
        #expect(Self.ancestry.descends(50, fromAny: [50]))
        #expect(Self.ancestry.descends(53, fromAny: [50]))
        #expect(!Self.ancestry.descends(61, fromAny: [50]))
        #expect(!Self.ancestry.descends(70, fromAny: [50]))
        #expect(!Self.ancestry.descends(53, fromAny: []))
    }

    /// The approval card names who asked by the kernel's peer pid: the nearest program that is neither cmux's CLI nor
    /// a shell (an agent's CLI call reads as the agent), never what the request says.
    @Test func theProgramThatAskedIsNamedPastCmuxsCLIAndShells() {
        let processes: [pid_t: (parent: pid_t, executable: String?)] = [
            60: (1, Self.cli),
            61: (60, "/bin/zsh"),
            62: (61, "/opt/homebrew/bin/claude"),
            63: (62, "/bin/bash"),
            64: (63, Self.cli),
        ]
        let ancestry = ControlPeerAncestry { processes[$0] }
        #expect(ancestry.name(of: 64, skipping: [Self.cli], cmux: 100, hosts: []) == "claude")
        #expect(ancestry.name(of: 61, skipping: [Self.cli], cmux: 100, hosts: []) == "zsh")
        #expect(ancestry.name(of: 99, skipping: [Self.cli], cmux: 100, hosts: []) == "pid 99")
    }

    /// A command typed at a cmux terminal's shell names no program: past cmux's CLI and the shell is cmux's terminal
    /// host, which runs from a copy outside the app bundle (cmux-tui `host_exe.rs`), or cmux itself. The card named
    /// the host ("cmux-holder asked") before.
    @Test func aCommandAtACmuxTerminalNamesNoProgram() {
        let host = "/Users/me/Library/Application Support/cmux-tui/host-exe/ab12/cmux-holder"
        let processes: [pid_t: (parent: pid_t, executable: String?)] = [
            100: (1, "/Applications/cmux.app/Contents/MacOS/cmux"),
            70: (1, host),
            71: (70, "/bin/zsh"),
            72: (71, Self.cli),
            80: (100, "/bin/zsh"),
            81: (80, Self.cli),
            90: (71, "/opt/homebrew/bin/claude"),
            91: (90, Self.cli),
        ]
        let ancestry = ControlPeerAncestry { processes[$0] }
        let hosts = ControlPeerAncestry.terminalHostFolders([:])
        #expect(ancestry.name(of: 72, skipping: [Self.cli], cmux: 100, hosts: hosts) == nil)
        #expect(ancestry.name(of: 81, skipping: [Self.cli], cmux: 100, hosts: hosts) == nil)
        #expect(ancestry.name(of: 91, skipping: [Self.cli], cmux: 100, hosts: hosts) == "claude")
        #expect(ancestry.name(of: 72, skipping: [Self.cli], cmux: 100, hosts: []) == "cmux-holder")
        #expect(ControlPeerAncestry.terminalHostFolders(["CMUX_TUI_HOST_EXE_DIR": "/tmp/hosts"]).contains("/tmp/hosts/"))
    }

    @Test func automationModeRefusesAPeerDescendedFromARunningHelper() {
        let peer = ControlSocketServer.Peer(pid: getpid(), uid: getuid(), consent: nil)
        func admitted(_ untrusted: Set<pid_t>) -> Bool {
            let configuration = ControlSocketServer.Configuration(path: "/tmp/unused.sock", accessMode: .automation,
                                                                 untrustedProcesses: { untrusted })
            return ControlAuthorizer(configuration: configuration, peer: peer).isPeerAdmitted
        }
        #expect(admitted([]))
        #expect(!admitted([getpid()]))
        #expect(!admitted([getppid()]))
    }
}
