import CmuxNextDaemon
@testable import CmuxNextHomeEngine
import Foundation
import Testing

/// A dev build's Chief owner runs in the build's own space. An owner an older build of the same tag started
/// (before `CMUX_BUILD_SPACE` reached it) still calls nightly's cloud data, so the app restarts it, once it is idle,
/// in its build's space. NIGHTLY's shared home is never restarted for this.
@Suite struct ChiefOwnerBuildSpaceTests {
    static func home(_ buildID: String) throws -> ChiefHome {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("chief-space-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return ChiefHome(root: root, isolated: false, buildID: buildID)
    }

    @Test func anOwnerWithNoRecordIsInAnotherSpaceForADevBuild() async throws {
        let home = try Self.home("com.cmuxterm.app.debug.my-tag")
        let env = ["CMUX_BUILD_SPACE": "dev:my-tag"]
        #expect(await ChiefConversationOwner.ownerInOtherSpace(home: home, environment: env, pid: 7, generation: "one"))
    }

    @Test func anOwnerStartedInThisSpaceIsKept() async throws {
        let home = try Self.home("com.cmuxterm.app.debug.my-tag")
        let env = ["CMUX_BUILD_SPACE": "dev:my-tag"]
        await ChiefConversationOwner.recordBuildSpace(home: home, environment: env, pid: 7, generation: "one")
        #expect(!(await ChiefConversationOwner.ownerInOtherSpace(home: home, environment: env, pid: 7, generation: "one")))
        let other = ["CMUX_BUILD_SPACE": "dev:other"]
        #expect(await ChiefConversationOwner.ownerInOtherSpace(home: home, environment: other, pid: 7, generation: "one"))
    }

    @Test func ownerEnvironmentKeepsTheRunningOwnersSpaceUntilAConfirmedSpawn() async throws {
        let home = try Self.home("com.cmuxterm.app.debug.my-tag")
        let prior = ["CMUX_BUILD_SPACE": "dev:old"]
        await ChiefConversationOwner.recordBuildSpace(home: home, environment: prior, pid: 7, generation: "one")
        let env = ["CMUX_BUILD_SPACE": "dev:my-tag"]
        let environment = await ChiefConversationOwner.ownerEnvironment(home: home, process: env, resources: nil)
        #expect(environment["CMUX_BUILD_SPACE"] == "dev:my-tag")
        let record = ChiefConversationOwner.buildSpaceRecord(home: home)
        #expect(try String(contentsOf: record, encoding: .utf8) == "dev:old")
        await ChiefConversationOwner.recordBuildSpace(home: home, environment: environment, pid: 8, generation: "two")
        #expect(try String(contentsOf: record, encoding: .utf8) == "dev:my-tag")
    }

    @Test func aPrivateOwnerKeepsItsSettingsUntilAConfirmedSpawn() async throws {
        let home = try Self.home("com.cmuxterm.app.debug.my-tag")
        let file = URL(fileURLWithPath: "/private/tmp/tag-a/debug-tunables.json")
        let other = URL(fileURLWithPath: "/private/tmp/tag-b/debug-tunables.json")
        let env = ["CMUX_NEXT_DEBUG_TUNABLES_FILE": other.path]
        func differs(_ path: URL?, pid: Int32 = 7, generation: String = "one") async -> Bool {
            await ChiefConversationOwner.ownerInOtherSpace(home: home, environment: env, pid: pid,
                                                           generation: .init(rawValue: generation), debugTunablesFile: path)
        }
        #expect(await differs(file))
        await ChiefConversationOwner.recordBuildSpace(home: home, environment: env, pid: 7, generation: "one",
                                                       debugTunablesFile: file)
        _ = ChiefConversationOwner.ownerEnvironment(home: home, process: env, brains: nil, debugTunablesFile: other)
        #expect(!(await differs(file)))
        #expect(await differs(file, pid: 8))
        #expect(await differs(file, generation: "two"))
        #expect(await differs(other))
        #expect(await differs(nil))
        _ = ChiefConversationOwner.ownerEnvironment(home: home, process: env, brains: nil)
        #expect(await differs(nil))
        await ChiefConversationOwner.recordBuildSpace(home: home, environment: env, pid: 8, generation: "two")
        #expect(!(await differs(nil, pid: 8, generation: "two")))
        #expect(!(await differs(nil, pid: 9, generation: "three")))
        #expect(await differs(file, pid: 9, generation: "three"))
    }

    @Test @MainActor func reconnectChecksOnlyTheNewPrivateOwnerEvenWhenAWakeSupersedesItsHandshake() async throws {
        let initial = DaemonIdentity(pid: 7, generation: "one")
        let changed = DaemonIdentity(pid: 7, generation: "two")
        let replacement = DaemonIdentity(pid: 8, generation: "two")
        for shared in [false, true] {
            let home = try Self.home(shared ? ChiefHome.nightlyBundleID : "com.cmuxterm.app.debug.my-tag")
            let (wakes, feed) = AsyncStream<DaemonIdentity>.makeStream()
            feed.yield(initial)
            feed.yield(changed)
            feed.yield(changed)
            feed.yield(replacement)
            feed.finish()
            var checks: [DaemonIdentity] = []
            await ChiefConversationOwner.monitorRestarts(home: home, initial: initial, restart: nil, wakes: wakes) {
                checks.append($0)
                return nil
            }
            #expect(checks == (shared ? [] : [changed, replacement]))
        }
    }

    @Test @MainActor func aReconnectRechecksIdleWithoutReloadingSettingsAndStopsAfterSuccess() async throws {
        let home = try Self.home("com.cmuxterm.app.debug.my-tag")
        let owner = DaemonIdentity(pid: 7, generation: "one")
        let (wakes, feed) = AsyncStream<DaemonIdentity>.makeStream()
        for _ in 0..<3 { feed.yield(owner) }
        feed.finish()
        var attempts = 0
        var checks = 0
        await ChiefConversationOwner.monitorRestarts(home: home, initial: owner, restart: {
            attempts += 1
            return attempts == 1 ? .waiting : .started
        }, wakes: wakes) { _ in
            checks += 1
            return nil
        }
        #expect(attempts == 2)
        #expect(checks == 0)
    }

    @Test func aReleaseOwnerWithoutDebugSettingsKeepsItsSpaceWhenItsGenerationChanges() async throws {
        let home = try Self.home("com.cmuxterm.app")
        #expect(ChiefConversationOwner.mayRestartForInstallKey(home: home))
        await ChiefConversationOwner.recordBuildSpace(home: home, environment: [:], pid: 7, generation: "one")
        #expect(!(await ChiefConversationOwner.ownerInOtherSpace(home: home, environment: [:], pid: 8, generation: "two")))
    }

    @Test func nightlysSharedHomeIsNeverRestartedForASpace() async throws {
        let home = try Self.home(ChiefHome.nightlyBundleID)
        let file = URL(fileURLWithPath: "/private/tmp/tag-a/debug-tunables.json")
        let env = ["CMUX_BUILD_SPACE": "dev:my-tag"]
        #expect(!(await ChiefConversationOwner.ownerInOtherSpace(home: home, environment: env, pid: 7, generation: "one",
                                                                 debugTunablesFile: file)))
    }
}
