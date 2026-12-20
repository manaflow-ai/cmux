import Foundation
import Testing
@testable import CmuxNextDaemon

/// cmuxterm-hq#6338: the Chief owner's environment held the main thread 2.86 s at launch
/// (`ChiefConversationOwner.start` -> `ownerEnvironment` -> acpmux's team-signature check, a read
/// of the whole executable). The launcher now takes that environment as a provider that runs only
/// when preparing a possible spawn, never while the launcher is made.
struct ChiefOwnerEnvironmentLazyTests {
    @Test func privateRepairsRearmOnlyAfterAConfirmedSuccessor() {
        let initial = DaemonIdentity(pid: 7, generation: "one")
        let broken = DaemonIdentity(pid: 8, generation: "two")
        let good = DaemonIdentity(pid: 8, generation: "three")
        let later = DaemonIdentity(pid: 9, generation: "four")
        for reason in [DaemonHandoffState.ChiefRepair.installKey, .buildSpace] {
            let state = DaemonHandoffState()
            #expect(state.reserve(bundled: "release"))
            state.confirmChief(initial)
            #expect(state.beginChief(reason, owner: broken))
            state.cancel(pid: broken.pid)
            state.confirmChief(initial)
            #expect(!state.beginChief(reason, owner: later))
            state.confirmChief(good)
            #expect(state.beginChief(reason, owner: later))
            #expect(!state.beginChief(reason, owner: later))
            #expect(!state.reserve(bundled: "release"))
        }
    }

    @Test func onlyThePreparedOwnerCanSupplyTheLiveDebugSettingsFile() async throws {
        let state = FileManager.default.temporaryDirectory
            .appendingPathComponent("chief-debug-settings-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let key = "CMUX_NEXT_DEBUG_TUNABLES_FILE"
        let file = state.appendingPathComponent("debug-tunables.json").path
        let inherited = [DaemonLauncher.binaryOverrideKey: "/bin/sh", key: "/other-build/settings.json"]
        let prepared = try DaemonLauncher.forChief(
            session: "chief-settings-test", stateDirectory: state, processEnvironment: inherited,
            ownerEnvironment: { [key: file, "CMUX_TAG": "another-build"] })
        let enabled = await prepared.ensureEnvironment()
        #expect(enabled[key] == file)
        #expect(enabled["CMUX_TAG"] == nil)
        let ordinary = try DaemonLauncher.forChief(
            session: "chief-settings-test", stateDirectory: state, processEnvironment: inherited)
        let fallback = await ordinary.ensureEnvironment()
        #expect(fallback[key] == nil)
        let unavailable = try DaemonLauncher.forChief(
            session: "chief-settings-test", stateDirectory: state, processEnvironment: inherited,
            ownerEnvironment: { [:] })
        let disabled = await unavailable.ensureEnvironment()
        #expect(disabled[key] == nil)
    }

    @Test(arguments: ["fast", "running", "started", "restarted", "replaced"])
    func preparingAnEnvironmentDoesNotClaimAnExistingOwner(_ status: String) async throws {
        let state = FileManager.default.temporaryDirectory
            .appendingPathComponent("chief-attach-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let cli = state.appendingPathComponent("cmux-tui")
        let response = status == "fast" ? "running" : status
        // The status fast path and the ensure race both reuse the old owner.
        let script = """
        #!/bin/sh
        case "$5" in
          status) test "\(status)" = fast || exit 1 ;;
          ensure) ;;
          *) exit 1 ;;
        esac
        echo '{"status":"\(response)","pid":8,"generation":"two","socket":"/tmp/chief-attach.sock","session":"attach"}'
        """
        try #require(FileManager.default.createFile(atPath: cli.path, contents: Data(script.utf8),
                                                    attributes: [.posixPermissions: 0o700]))
        let starts = Calls()
        let prepared = Calls()
        let launcher = try DaemonLauncher.forChief(
            session: "attach", stateDirectory: state, processEnvironment: [DaemonLauncher.binaryOverrideKey: cli.path],
            ownerStarted: { result in
                #expect(result.pid == 8)
                #expect(result.generation == "two")
                await starts.bump()
            }, ownerEnvironment: {
                await prepared.bump()
                return ["CMUX_NEXT_DEBUG_TUNABLES_FILE": "/new/debug-tunables.json"]
            })
        let actual = try await launcher.ensure()
        #expect(actual.status == response)
        #expect(await prepared.count == 1)
        #expect(await starts.count == (response == "running" ? 0 : 1))
    }

    @Test func theOwnersEnvironmentIsBuiltLazily() async throws {
        let state = FileManager.default.temporaryDirectory
            .appendingPathComponent("chief-owner-env-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: state) }
        let calls = Calls()
        let launcher = try DaemonLauncher.forChief(
            session: "chief-owner-env-test", stateDirectory: state,
            processEnvironment: [DaemonLauncher.binaryOverrideKey: "/bin/sh"],
            ownerEnvironment: {
                await calls.bump()
                // The slow signature check this provider stands for.
                try? await Task.sleep(for: .milliseconds(500))
                return ["PATH": "/usr/bin", "CMUX_TUI_CHIEF_BRAINS": "{}", "CMUX_TAG": "a-build"]
            })

        #expect(await calls.count == 0)

        let environment = await launcher.ensureEnvironment()
        #expect(await calls.count == 1)
        #expect(environment["CMUX_TUI_CHIEF_BRAINS"] == "{}")
        #expect(environment["PATH"] == "/usr/bin")
        // Still only the Chief's kept variables: never a build's identity.
        #expect(environment["CMUX_TAG"] == nil)
        #expect(environment["CMUX_TUI_STATE_DIR"] == state.path)
    }
}

private actor Calls {
    var count = 0
    func bump() { count += 1 }
}
