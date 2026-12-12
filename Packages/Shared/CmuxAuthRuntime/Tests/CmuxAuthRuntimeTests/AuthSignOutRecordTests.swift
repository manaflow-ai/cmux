import CMUXAuthCore
import Foundation
import Testing
@testable import CmuxAuthRuntime

/// Leo: "why would an update sign me out?" Each local sign-out is kept in the app's own folder with its reason,
/// time and caller, so the next one can be traced after the os_log has purged it.
@MainActor
@Suite struct AuthSignOutRecordTests {
    private func directory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("signout-\(UUID().uuidString)", isDirectory: true)
    }

    @Test func launchRestoreWithNothingStoredRecordsWhyAndWhere() async throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = AuthSignOutLog(directory: dir, context: ["build": "42"])
        let store = FakeKeyValueStore()
        let client = FailingReadsTokenStoreAuthClient(access: nil, refresh: nil, user: nil, failingReads: 0)
        let coordinator = AuthCoordinator(
            client: client,
            sessionCache: CMUXAuthSessionCache(keyValueStore: store, key: "has_tokens"),
            userCache: CMUXAuthIdentityStore(keyValueStore: store, key: "cached_user"),
            teamSelection: CMUXAuthTeamSelectionStore(keyValueStore: store, key: "selected_team"),
            anchor: FakeAnchor(),
            config: .test,
            launch: .plain(),
            signOutRecorder: log.append
        )

        coordinator.start()
        await coordinator.awaitBootstrapped()

        let records = log.records()
        #expect(records.count == 1)
        let record = try #require(records.first)
        #expect(record.reason == "launch restore found no session")
        #expect(record.detail == "tokens=none cachedUser=false hasTokensFlag=false")
        #expect(record.caller.hasPrefix("CmuxAuthRuntime/AuthCoordinator+SessionPriming.swift:"))
        #expect(record.hadCachedUser == false)
        #expect(record.context == ["build": "42"])
        #expect(coordinator.lastSignOutRecord?.reason == record.reason)
        let mode = try FileManager.default.attributesOfItem(atPath: log.file.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
    }

    @Test func logKeepsOnlyTheNewestLines() throws {
        let dir = directory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = AuthSignOutLog(directory: dir, limit: 3)
        for index in 0..<5 {
            log.append(AuthSignOutRecord(reason: "r\(index)", at: Date(timeIntervalSince1970: Double(index)),
                                         caller: "T.swift:\(index)", hadCachedUser: true, hadTokensFlag: true))
        }
        #expect(log.records().map(\.reason) == ["r2", "r3", "r4"])
    }
}
