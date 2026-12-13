import Foundation
@testable import CmuxNextUpdater
import Testing

@MainActor @Suite(.serialized) struct WhatsNewLastUpdateStoreTests {
    @Test func stagedRecordIsOnDiskAfterTheStagingWorkDrains() async throws {
        let bundleID = "com.cmuxterm.test.whats-new-store.\(UUID().uuidString)"
        let identity = UpdateBuildIdentity(bundleIdentifier: bundleID, shortVersion: "1.0.0", build: "100",
                                           minimumSystemVersion: nil,
                                           infoFeedURL: "https://files-next.cmux.com/nightly-next/appcast-arm64.xml",
                                           hasPublicKey: false)
        let suiteName = "WhatsNewLastUpdateStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let updater = UpdaterService(identity: identity, policy: ManagedUpdatePolicy { false }, defaults: defaults,
                                     enableSparkle: false, recordsUpdates: true,
                                     now: { Date(timeIntervalSince1970: 1_800_000_000) })
        updater.stagedVersion = "1.1.0"
        updater.stagedBuild = { "200" }
        let store = try #require(updater.lastUpdates)
        defer { store.clear() }

        updater.recordStagedUpdate()
        await updater.work.shutdown()

        #expect(store.take(for: "200")?.toBuild == "200")
    }
}
