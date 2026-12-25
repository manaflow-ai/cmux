import Darwin
import Foundation
import Testing
@testable import CmuxNextDaemon

/// The version handoff's rule: which running owner is another build than the bundled binary.
/// Pure: no daemon runs.
struct DaemonVersionDecisionTests {
    private func decide(_ running: DaemonBuildStamp, _ bundled: DaemonBuildStamp?) -> DaemonVersionDecision {
        DaemonLauncher.versionDecision(running: running, bundled: bundled)
    }

    @Test func sshUnknownAndUnrelatedProcessesAreNeverLoginHandoffTargets() {
        var token = audit_token_t()
        token.val.1 = 501
        token.val.5 = 4242
        token.val.6 = 100023
        func stale(pid: Int32 = 4242, uid: UInt32 = 501, graphic: UInt32?) -> Bool {
            DaemonLoginSession.confirmedMismatch(pid: pid, token: token, uid: uid, lookup: { $0 == .max ? 100838 : graphic }) == true
        }
        #expect(stale(graphic: 100023))
        #expect(!stale(graphic: nil))
        #expect(!stale(graphic: 100024))
        #expect(!stale(uid: 502, graphic: 100023))
        #expect(!stale(pid: 4141, graphic: 100023))
    }

    @Test func loginRepairRequiresTwoDifferentKnownGuiLoginsAndThisLaunchersSession() {
        #expect(DaemonLoginSession.outlived(app: 100838, owner: 100023))
        #expect(!DaemonLoginSession.outlived(app: 100838, owner: 100838))
        #expect(!DaemonLoginSession.outlived(app: nil, owner: 100023))
        #expect(!DaemonLoginSession.outlived(app: 100838, owner: nil))
        #expect(!DaemonLoginSession.outlived(app: 100838, owner: .max))
        #expect(!DaemonLoginSession.outlived(app: 100838, owner: UInt32.max - 1))
        #expect(!DaemonLoginSession.outlived(app: 100838, owner: 0))
        for session in ["cmux-app", "cmux-chief-test"] {
            let launcher = DaemonLauncher(configuration: .init(binary: URL(fileURLWithPath: "/test/cmux"),
                                                               session: session, binaryIsBundled: true), environment: { [:] })
            var identity = DaemonIdentity(session: session, pid: 4242, generation: DaemonGeneration(rawValue: "login"))
            #expect(DaemonLoginHandoff(launcher, probe: { $0 == 4242 }).needed(identity))
            #expect(!DaemonLoginHandoff(launcher, probe: { _ in false }).needed(identity))
            identity.session = "other"
            #expect(!DaemonLoginHandoff(launcher, probe: { _ in true }).needed(identity))
            identity.session = session
            identity.pid = 0
            #expect(!DaemonLoginHandoff(launcher, probe: { _ in true }).needed(identity))
        }
    }

    /// Two packaged builds: `build_id` is the stamped commit.
    @Test func stampedBuildsCompareByBuild() {
        let abc = DaemonBuildStamp(commit: "abc1234", id: "abc1234")
        let def = DaemonBuildStamp(commit: "def5678", id: "def5678")
        #expect(decide(abc, abc) == .keep("same build"))
        #expect(decide(abc, def) == .restart(running: "abc1234", bundled: "def5678"))
    }

    /// An owner older than `daemon-build-v1` reports no `build_id`: the stamped commits decide.
    @Test func anOwnerWithoutBuildIDComparesCommits() {
        let old = DaemonBuildStamp(commit: "abc1234", id: nil)
        #expect(decide(old, DaemonBuildStamp(commit: "abc1234", id: "abc1234")) == .keep("same build"))
        #expect(decide(old, DaemonBuildStamp(commit: "def5678", id: "def5678"))
            == .restart(running: "abc1234", bundled: "def5678"))
    }

    /// Two unstamped builds of one commit with different uncommitted edits: no `build_commit`, and
    /// `build_id` carries the dirty hash. The owner runs the other edits, so it is handed off. On
    /// the code before this fix the null commit kept it with no notice ("running build unknown").
    @Test func aDirtyBuildOfTheSameCommitIsHandedOff() {
        let running = DaemonBuildStamp(commit: nil, id: "abc1234-dirty.aaaa")
        let bundled = DaemonBuildStamp(commit: nil, id: "abc1234-dirty.bbbb")
        #expect(decide(running, bundled) == .restart(running: "abc1234-dirty.aaaa", bundled: "abc1234-dirty.bbbb"))
        #expect(decide(running, running) == .keep("same build"))
    }

    /// One commit stamped on both, but the identities differ: the identity decides, not the commit.
    @Test func theBuildIDDecidesOverTheCommit() {
        let running = DaemonBuildStamp(commit: "abc1234", id: "abc1234-dirty.aaaa")
        let bundled = DaemonBuildStamp(commit: "abc1234", id: "abc1234-dirty.bbbb")
        #expect(decide(running, bundled) == .restart(running: "abc1234-dirty.aaaa", bundled: "abc1234-dirty.bbbb"))
    }

    /// When nothing can be compared the owner is kept, and the reason says which side is unknown.
    @Test func anUnknownBuildIsKeptWithItsReason() {
        let known = DaemonBuildStamp(commit: "abc1234", id: "abc1234")
        #expect(decide(DaemonBuildStamp(commit: nil, id: nil), known) == .keep("running build unknown"))
        #expect(decide(known, nil) == .keep("bundled build unknown"))
        #expect(decide(known, DaemonBuildStamp(commit: nil, id: nil)) == .keep("bundled build unknown"))
    }

    /// `cmux --version --json` and `identify` give the same two fields.
    @Test func theStampReadsTheVersionJSONAndIdentify() throws {
        let json = Data(#"{"app":"cmux-tui","build_identity":"abc1234-dirty.aaaa","build_commit":null}"#.utf8)
        #expect(DaemonBuildStamp(versionJSON: json) == DaemonBuildStamp(commit: nil, id: "abc1234-dirty.aaaa"))
        #expect(DaemonBuildStamp(versionJSON: Data("cmux 0.1.0".utf8)) == nil)
        let identity = DaemonIdentity(buildCommit: "", buildID: "abc1234", generation: DaemonGeneration(rawValue: "stamp-test"))
        #expect(DaemonBuildStamp(identity: identity) == DaemonBuildStamp(commit: nil, id: "abc1234"))
    }

    /// An owner of the bundled build whose executable's file is gone (it outlived a deleted copy of
    /// the app) is restarted: its app host went with that bundle, so every apps request failed
    /// with "this daemon has no app host" (the Cloud list on the GUI probe, 2026-11-25).
    @Test func anOwnerWhoseExecutableIsGoneRestarts() {
        let build = DaemonBuildStamp(commit: "131be44", id: "131be44")
        let owner = DaemonIdentity(buildCommit: "131be44", buildID: "131be44", pid: 4242,
                                   generation: DaemonGeneration(rawValue: "gone-test"))
        #expect(DaemonLauncher.launchDecision(running: owner, bundled: build, executableGone: { _ in true })
            == .restart(running: "131be44 (executable gone)", bundled: "131be44"))
        #expect(DaemonLauncher.launchDecision(running: owner, bundled: build, executableGone: { _ in false })
            == .keep("same build"))
        // Unknown bundled build: nothing to restart into.
        #expect(DaemonLauncher.launchDecision(running: owner, bundled: nil, executableGone: { _ in true })
            == decide(DaemonBuildStamp(identity: owner), nil))
    }

    /// The real check reads the owner's `cli_path`: a file that exists keeps it, a path with no
    /// file is gone, and an owner that reports no path is never called gone.
    @Test func theLiveCheckReadsTheOwnersCLIPath() {
        let generation = DaemonGeneration(rawValue: "gone-test")
        let here = DaemonIdentity(generation: generation, cliPath: CommandLine.arguments[0].hasPrefix("/")
            ? CommandLine.arguments[0] : "/bin/sh")
        #expect(!DaemonLauncher.runsGoneExecutable(here))
        let gone = DaemonIdentity(generation: generation, cliPath: "/nonexistent/cmux-probe-work/cmux.app/Contents/Resources/bin/cmux")
        #expect(DaemonLauncher.runsGoneExecutable(gone))
        #expect(!DaemonLauncher.runsGoneExecutable(DaemonIdentity(generation: generation)))
    }
}
