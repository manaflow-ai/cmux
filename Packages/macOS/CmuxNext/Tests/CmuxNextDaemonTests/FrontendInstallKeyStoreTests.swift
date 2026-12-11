import CmuxNextDaemon
import Foundation
import Testing

struct FrontendInstallKeyStoreTests {
    @Test func unsignedReleaseSessionUsesSessionKeyDirectory() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-install-key-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = FrontendInstallKeyStores.forApp(stateDirectory: nil, session: "cmux-app", nextSupport: root, team: nil)
        let fileStore = try #require(store as? FileFrontendInstallKeyStore)
        #expect(fileStore.file.path == root.appendingPathComponent("sessions/cmux-app/frontend-install-key").path)

        let first = try #require(fileStore.loadOrCreate())
        let second = try #require(fileStore.loadOrCreate())
        #expect(first == second)
    }

    @Test func signedBuildNeverGetsInstallKeyStore() {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-install-key-signed-\(UUID().uuidString)", isDirectory: true)
        #expect(FrontendInstallKeyStores.forApp(stateDirectory: root, session: "cmux-app", nextSupport: root, team: "7WLXT3NR37") == nil)
        #expect(FrontendInstallKeyStores.forApp(stateDirectory: nil, session: "cmux-app", nextSupport: root, team: "7WLXT3NR37") == nil)
    }

    @Test func unsignedTaggedBuildKeepsKeyInStateDirectory() throws {
        let state = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-install-key-tag-\(UUID().uuidString)", isDirectory: true)
        let next = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-install-key-next-\(UUID().uuidString)", isDirectory: true)

        let store = FrontendInstallKeyStores.forApp(stateDirectory: state, session: "cmux-app-foo", nextSupport: next, team: nil)
        let fileStore = try #require(store as? FileFrontendInstallKeyStore)
        #expect(fileStore.file.path == state.appendingPathComponent("frontend-install-key").path)
    }
}
