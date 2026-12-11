import CmuxNextWakeups
import Foundation
@testable import CmuxNextUpdater
import Testing

/// The automatic-install preflight must not perform the atomic What's New write on the main actor.
@MainActor @Suite(.serialized) struct WhatsNewLastUpdateRecordTests {
    @Test func automaticInstallQueuesTheRecordAndShutdownDrainsIt() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("whats-new-record-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = WhatsNewLastUpdateStore(url: root.appendingPathComponent("last-update.json"))
        let release = DispatchSemaphore(value: 0)
        let (startedStream, started) = AsyncStream<Void>.makeStream()
        let work = BackgroundWork(label: "test.whats-new-record")
        work.post(.userVisible, mayBlock: .files, shutdown: .blockShutdown) {
            started.yield()
            release.wait()
        }
        var iterator = startedStream.makeAsyncIterator()
        #expect(await iterator.next() != nil)

        let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.whats-new-record", shortVersion: "1.0.0", build: "100",
                                           minimumSystemVersion: nil, infoFeedURL: nil, hasPublicKey: false)
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, enableSparkle: false,
                                     recordsUpdates: true, work: work, lastUpdateStore: store)
        updater.stagedBuild = { "200" }
        updater.stagedVersion = "2.0.0"
        updater.preflightOverride = { nil }

        #expect(updater.updaterPrepareAutomaticInstall())
        #expect(!FileManager.default.fileExists(atPath: store.url.path), "automatic preparation wrote on the main actor")

        release.signal()
        await work.shutdown()
        let record = store.take(for: "200")
        #expect(record?.fromBuild == "100")
        #expect(record?.toVersion == "2.0.0")
    }

    @Test func automaticInstallLeavesRecordingDisabledWhenUpdatesAreNotRecorded() {
        let identity = UpdateBuildIdentity(bundleIdentifier: "com.cmuxterm.app.whats-new-record-disabled", shortVersion: "1.0.0", build: "100",
                                           minimumSystemVersion: nil, infoFeedURL: nil, hasPublicKey: false)
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, enableSparkle: false,
                                     recordsUpdates: false)
        updater.stagedBuild = { "200" }
        updater.stagedVersion = "2.0.0"

        updater.recordForAutomaticInstall()

        #expect(updater.recordedUpdate == nil)
    }
}
