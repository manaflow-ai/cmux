import CmuxNextActions
import Foundation
import Testing
@testable import CmuxNextSettings

/// cmux#86216: a profile written for classic cmux keeps its locks after the update to 2.0.
struct ClassicManagedKeysTests {
    private func read(own: [String: JSONValue] = [:], classic: [String: JSONValue],
                      forced: Bool = true) -> ManagedPreferences {
        ManagedPreferences(forced: own).addingClassic { key in classic[key].map { ($0, forced) } }
    }

    @Test func aClassicProfileKeepsItsLocks() {
        let policy = read(classic: [
            "DisableCloud": true, "DisableRemoteConnections": true, "DisableRemoteControl": true,
            "DisableIrohNetworking": true, "DisableTelemetry": true,
        ]).forced
        #expect(ManagedPreferences.disabledFeatures(in: policy).features == [.cloud, .remoteHosts])
        #expect(policy["mobile.allowIPhoneConnections"] == .bool(false))
        #expect(policy["DisableTelemetry"] == .bool(true))
        #expect(policy["DisableDeviceDiscovery"] == .bool(true))
    }

    /// Classic read `<integer>1</integer>` as on.
    @Test func aSwitchWrittenAsANumberStillHolds() {
        let policy = read(classic: ["DisableCloud": 1, "DisableFileTransfer": 1, "BrowserAllowLocalhost": 0, "DisableTelemetry": 2]).forced
        #expect(ManagedPreferences.disabledFeatures(in: policy).features == [.cloud])
        #expect(policy["DisableFileTransfer"] == .bool(true))
        #expect(policy["BrowserAllowLocalhost"] == .bool(false))
        #expect(policy["DisableTelemetry"] == 2)
    }

    /// `<data>` where a policy belongs still reaches the policy, which closes on it; a setting is dropped.
    @Test func aForcedPolicyWithNoJSONFormIsKeptAsABrokenValue() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("cn-managed-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: url) }
        let values: [String: Any] = ["DisabledFeatures": Data([1]), "BrowserURLAllowlist": Date(), "appearance.borders": Data([1])]
        try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0).write(to: url)
        let forced = PlistManagedPreferenceReader(url: url).read().forced
        #expect(forced == ["DisabledFeatures": .null, "BrowserURLAllowlist": .null])
        #expect(!ManagedPreferences.disabledFeatures(in: forced).features.isEmpty)
    }

    /// cmux#89361: the browser and socket locks of classic, under their own names.
    @Test func aClassicProfileKeepsItsBrowserAndSocketLocks() {
        let policy = read(classic: [
            "BrowserURLAllowlist": ["*.example.com"], "BrowserAllowLocalhost": false, "BrowserAllowLocalFiles": false,
            "DisableTLSTrustBypass": true, "DisableEmbeddedBrowser": true, "SocketControlMode": "cmuxOnly",
        ]).forced
        #expect(policy["BrowserURLAllowlist"] == ["*.example.com"])
        #expect(policy["BrowserAllowLocalhost"] == .bool(false))
        #expect(policy["BrowserAllowLocalFiles"] == .bool(false))
        #expect(policy["DisableTLSTrustBypass"] == .bool(true))
        #expect(policy["browser.enabled"] == .bool(false))
        #expect(policy["SocketControlMode"] == "cmuxOnly")
    }

    @Test func aValueThePersonWroteIsNotAPolicy() {
        #expect(read(classic: ["DisableCloud": true, "DisableTelemetry": true], forced: false) == .empty)
    }

    @Test func cmuxsOwnDomainKeepsItsValues() {
        let own: [String: JSONValue] = ["DisabledFeatures": ["apps"], "DisableAutoUpdate": false]
        let policy = read(own: own, classic: ["DisableAutoUpdate": true, "DisableCloud": true]).forced
        #expect(policy["DisableAutoUpdate"] == .bool(false))
        #expect(ManagedPreferences.disabledFeatures(in: policy).features == [.apps, .cloud])
    }

    /// The cases cmux-config's `managed::classic` is tested against, so the app and the daemon read a profile alike.
    @Test func theSharedCasesHold() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { root.deleteLastPathComponent() }
        let file = root.appending(path: "cmux-tui/crates/cmux-config/src/managed/classic_cases.json")
        guard case .array(let cases) = try JSONValue.parse(Data(contentsOf: file)) else {
            Issue.record("classic_cases.json holds no list")
            return
        }
        var seen: Set<String> = []
        for item in cases {
            guard case .object(let own)? = item["own"], case .object(let classic)? = item["classic"],
                  case .object(let forced)? = item["forced"] else {
                Issue.record("not a case: \(item)")
                continue
            }
            seen.formUnion(classic.keys)
            #expect(read(own: own, classic: classic).forced == forced, "\(item)")
        }
        #expect(seen.isSuperset(of: ManagedPreferences.classicKeys.keys))
    }
}
