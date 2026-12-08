@testable import CmuxNextCloud
import Foundation
import Testing

@Suite struct CloudGitHubLoginConsentTests {
    @Test func syncLifecycleIsEnabledByDefaultAndDisabledOnlyExplicitly() {
        #expect(CloudDaemon.gitHubLoginSyncEnabled(environment: [:]))
        #expect(CloudDaemon.gitHubLoginSyncEnabled(environment: ["CMUX_GITHUB_LOGIN_SYNC": "1"]))
        #expect(CloudDaemon.gitHubLoginSyncEnabled(environment: ["CMUX_GITHUB_LOGIN_SYNC": "true"]))
        #expect(!CloudDaemon.gitHubLoginSyncEnabled(environment: ["CMUX_GITHUB_LOGIN_SYNC": "0"]))
        #expect(!CloudDaemon.gitHubLoginSyncEnabled(environment: ["CMUX_GITHUB_LOGIN_SYNC": "false"]))
        #expect(!CloudDaemon.gitHubLoginSyncEnabled(environment: ["CMUX_GITHUB_LOGIN_SYNC": "FALSE"]))
        #expect(CloudDaemon.gitHubLoginSetting(on: true, policyOff: false) == "on")
        #expect(CloudDaemon.gitHubLoginSetting(on: false, policyOff: false) == "off")
        #expect(CloudDaemon.gitHubLoginSetting(on: false, policyOff: true) == "policy_off")
    }

    @Test func disabledSharingSendsSyncOffOrPolicyOffToForgetCarriedLogins() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cmux-gh-sync-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let capture = dir.appendingPathComponent("stdin.json")
        let helper = dir.appendingPathComponent("fake-cmux.sh")
        let script = """
        #!/bin/sh
        cat > "\(capture.path)"
        if grep -q '"policy_off"' "\(capture.path)"; then
          printf '{"ok":true,"carry":"forgotten"}\n'
        else
          printf '{"ok":true,"carry":"off"}\n'
        fi
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: helper.path)

        var daemon = CloudDaemon(baseURL: URL(string: "https://api.example.invalid")!, tokens: {
            ("test-access", "test-refresh")
        }, teamID: { nil }, appVersion: "test", sendsStackSession: false)
        daemon.machineIO = .init(binary: helper, cacheDirectory: dir, work: .init())

        let offResult = await daemon.carryGitHubLogin("test-machine", if: false, policyOff: false)
        #expect(offResult == nil)
        let offBody = try String(contentsOf: capture, encoding: .utf8)
        #expect(offBody.contains("\"op\":\"sync-github-login\"") || offBody.contains("\"op\" : \"sync-github-login\""))
        #expect(offBody.contains("\"setting\":\"off\"") || offBody.contains("\"setting\" : \"off\""))

        let policyResult = await daemon.carryGitHubLogin("test-machine", if: false, policyOff: true)
        #expect(policyResult == .forgotten)
        let policyBody = try String(contentsOf: capture, encoding: .utf8)
        #expect(policyBody.contains("\"policy_off\""))
    }

    @Test func childEnvironmentIncludesHomebrewAndLocalBinOnPath() {
        let env = CloudMachineIO.childEnvironment([
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": "/Users/test",
        ])
        let parts = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        #expect(parts.contains("/opt/homebrew/bin"))
        #expect(parts.contains("/usr/local/bin"))
        #expect(parts.contains("/Users/test/.local/bin"))
        #expect(parts.prefix(4) == ["/usr/bin", "/bin", "/usr/sbin", "/sbin"])
    }
}
