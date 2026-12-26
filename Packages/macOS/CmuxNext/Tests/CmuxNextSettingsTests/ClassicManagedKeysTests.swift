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

    @Test func theKeysReadAreTheOnesWithARule() throws {
        let answer = SettingsRust.answer("managed.classic", ["forced": [:], "classic": [:]])
        guard case .array(let keys)? = answer["keys"] else {
            Issue.record("no keys: \(answer)")
            return
        }
        #expect(Set(keys.compactMap(\.stringValue)) == Set(ManagedPreferences.classicKeys.keys))
    }

    /// The locks when Rust gives no answer (an error, or a reply without `forced`).
    private func readWithoutRust(own: [String: JSONValue], classic: [String: JSONValue],
                                 reply: JSONValue? = nil) -> [String: JSONValue] {
        ManagedPreferences(forced: own).addingClassic({ key in classic[key].map { ($0, true) } }, rust: { _, _ in
            guard let reply else { throw SettingsRust.Failure(status: 1) }
            return reply
        }).forced
    }

    @Test func noLockGoesAwayWhenRustGivesNoAnswer() {
        let all = Dictionary(uniqueKeysWithValues: ManagedPreferences.classicKeys.keys.map { ($0, JSONValue.bool(true)) })
        for reply in [nil, [:]] as [JSONValue?] {
            let policy = readWithoutRust(own: [:], classic: all, reply: reply)
            #expect(policy["DisableAutoUpdate"] == .bool(true))
            #expect(policy["DisableTelemetry"] == .bool(true))
            #expect(policy["mobile.allowIPhoneConnections"] == .bool(false))
            #expect(ManagedPreferences.disabledFeatures(in: policy).features == [.apps, .cloud, .computerUse, .remoteHosts])
            #expect(policy["browser.enabled"] == .bool(false))
            for key in ["DisableTLSTrustBypass", "DisableFileTransfer", "DisableDeviceDiscovery", "DisableAICredentialUpload"] {
                #expect(policy[key] == .bool(true), "\(key)")
            }
        }
    }

    @Test func theLocksAreTheSameWithAndWithoutRust() {
        let owns: [[String: JSONValue]] = [
            [:],
            ["DisabledFeatures": ["apps", "cloud"], "DisableAutoUpdate": false, "mobile.allowIPhoneConnections": false],
            ["DisabledFeatures": "cloud"],
        ]
        for key in ManagedPreferences.classicKeys.keys {
            for value in [true, false, "yes", 1, 0, 2, .null] as [JSONValue] {
                for own in owns {
                    let classic = [key: value]
                    #expect(readWithoutRust(own: own, classic: classic) == read(own: own, classic: classic).forced,
                            "\(key) = \(value), own \(own)")
                }
            }
        }
    }
}
