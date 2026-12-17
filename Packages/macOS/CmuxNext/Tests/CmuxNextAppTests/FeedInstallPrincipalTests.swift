@testable import CmuxNextApp
import CmuxNextCloud
import CmuxNextWakeups
import Darwin
import Foundation
import Testing

@Suite
struct FeedInstallPrincipalTests {
    @MainActor @Test func aNull401ReplyInvalidatesTheInstallTokenBeforeBodyValidation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let script = root.appendingPathComponent("cmux")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("""
            #!/bin/sh
            cat >/dev/null
            printf '%s\\n' '{"ok":true,"body":{"status":401,"reply":null}}'
            """.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: NSNumber(value: 0o700)], ofItemAtPath: script.path)

        let owner = MacTeamAuthOwner()
        let identity = MacInstallIdentity(store: .files(directory: root.appendingPathComponent("identity")),
                                          transport: owner, deviceName: "Test Mac", clientVersion: "2.4.0")
        try await identity.signedIn(stackUser: "stack_1", session: { "test-session" })
        let before = try await identity.installToken()
        let machineIO = CloudMachineIO(binary: script, cacheDirectory: root.appendingPathComponent("sessions"), work: BackgroundWork())
        let configuration = CloudConfiguration.resolve(bundleID: "com.cmuxterm.app.nightly", bundled: [:], process: [:], isDebugBuild: false)
        let principal = FeedInstallPrincipal(identity: identity, baseURL: URL(string: "https://owner.standin.invalid") ?? URL(fileURLWithPath: "/"),
                                              configuration: configuration, machineIO: { machineIO })

        await #expect(throws: FeedServiceError.self) {
            _ = try await principal.call("v1/read", ["op": "feed.adopt"])
        }
        let after = try await identity.installToken()
        #expect(after != before)
    }
}
