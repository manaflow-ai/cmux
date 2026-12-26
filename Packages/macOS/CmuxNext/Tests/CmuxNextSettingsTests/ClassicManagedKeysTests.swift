import CmuxNextActions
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

    /// Mac tests link the published Rust library, which has `managed.classic` only once a release with it is pinned.
    /// Until then the two tests that compare with Rust are skipped, never passed on the fallback alone.
    static let rustHasTheRule = (try? SettingsRust.call("managed.classic", ["forced": [:], "classic": [:]])) != nil

    @Test(.enabled(if: rustHasTheRule, "the pinned Rust library has no managed.classic yet"))
    func theKeysReadAreTheOnesWithARule() {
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
            #expect(ManagedPreferences.disabledFeatures(in: policy).features == [.cloud, .computerUse, .remoteHosts])
        }
    }

    @Test(.enabled(if: rustHasTheRule, "the pinned Rust library has no managed.classic yet"))
    func theLocksAreTheSameWithAndWithoutRust() {
        let owns: [[String: JSONValue]] = [
            [:],
            ["DisabledFeatures": ["apps", "cloud"], "DisableAutoUpdate": false, "mobile.allowIPhoneConnections": false],
            ["DisabledFeatures": "cloud"],
        ]
        for key in ManagedPreferences.classicKeys.keys {
            for value in [true, false, "yes", 1] as [JSONValue] {
                for own in owns {
                    let classic = [key: value]
                    #expect(readWithoutRust(own: own, classic: classic) == read(own: own, classic: classic).forced,
                            "\(key) = \(value), own \(own)")
                }
            }
        }
    }
}
