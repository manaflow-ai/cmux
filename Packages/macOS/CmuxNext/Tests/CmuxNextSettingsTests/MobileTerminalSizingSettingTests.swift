import CmuxNextSettings
import Testing

/// `mobile.siteDataHandoff`, `mobile.phoneFolderAccess`, `mobile.startFromPhone`, `mobile.terminalSizing` and
/// `mobile.terminalSizingOrder` (Settings > Mobile): the switches hostd hears, and this Mac's terminal sizing policy,
/// which the cmux-tui daemon applies and the iPhone app edits (cmux-next-ios/PROTOCOL.md "Terminal sizing policy").
struct MobileTerminalSizingSettingTests {
    private static func parse(_ mobile: [String: JSONValue]?) -> CmuxConfigSnapshot {
        let root: JSONValue = mobile.map { .object(["mobile": .object($0)]) } ?? .object([:])
        return CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: [])
    }

    @Test func fitsTheSmallestViewerUntilChanged() {
        let mobile = Self.parse(nil).mobile
        #expect(mobile.terminalSizing == .smallest)
        #expect(mobile.terminalSizingOrder.isEmpty)
    }

    /// T45: on by default, so an approved phone opens a Mac tab signed in as it is here; the person's explicit
    /// off (or MDM's) still holds.
    @Test func siteDataHandoffIsOnUntilThePersonTurnsItOff() throws {
        #expect(Self.parse(nil).mobile.siteDataHandoff)
        #expect(Self.parse([:]).mobile.siteDataHandoff)
        #expect(!Self.parse(["siteDataHandoff": .bool(false)]).mobile.siteDataHandoff)
        #expect(Self.parse(["siteDataHandoff": .bool(true)]).mobile.siteDataHandoff)
        #expect(try #require(SettingsSchema.descriptor(for: MobileSettings.siteDataHandoffPath)).defaultValue == .bool(true))
    }

    @Test func malformedSiteDataHandoffKeepsTheDefaultAndSaysWhy() {
        let snapshot = Self.parse(["siteDataHandoff": .string("yes")])
        #expect(snapshot.mobile.siteDataHandoff)
        #expect(snapshot.diagnostics.contains { $0.path == "mobile.siteDataHandoff" })
    }

    /// T45: paired phones can start cmux unless the person turned it off; an explicit false keeps the login item away.
    @Test func startFromPhoneIsOnUntilThePersonTurnsItOff() throws {
        #expect(Self.parse(nil).mobile.startFromPhone)
        #expect(!Self.parse(["startFromPhone": .bool(false)]).mobile.startFromPhone)
        #expect(Self.parse(["startFromPhone": .bool(true)]).mobile.startFromPhone)
        let malformed = Self.parse(["startFromPhone": .string("no")])
        #expect(malformed.mobile.startFromPhone)
        #expect(malformed.diagnostics.contains { $0.path == "mobile.startFromPhone" })
        let start = try #require(SettingsSchema.descriptor(for: MobileSettings.startFromPhonePath))
        #expect(start.defaultValue == .bool(true))
        #expect(start.kind == .toggle)
        // The person's off differs from the default now, so the file keeps it (a default is written as no key).
        #expect(start.isCustomized(in: .object(["mobile": .object(["startFromPhone": .bool(false)])])))
        #expect(!start.isCustomized(in: .object([:])))
    }

    @Test func phoneFolderAccessIsOnUntilThePersonTurnsItOff() {
        #expect(Self.parse(nil).mobile.phoneFolderAccess)
        #expect(!Self.parse(["phoneFolderAccess": .bool(false)]).mobile.phoneFolderAccess)
        #expect(Self.parse(["phoneFolderAccess": .bool(true)]).mobile.phoneFolderAccess)
    }

    @Test func malformedPhoneFolderAccessKeepsTheDefaultAndSaysWhy() {
        let snapshot = Self.parse(["phoneFolderAccess": .string("no")])
        #expect(snapshot.mobile.phoneFolderAccess)
        #expect(snapshot.diagnostics.contains { $0.path == "mobile.phoneFolderAccess" })
    }

    /// A toggle on the Mobile page, on by default, that only the person changes: an agent's
    /// `settings_set` never lets phones into this Mac's folders.
    @Test func phoneFolderAccessIsAUserOnlyToggle() throws {
        let folders = try #require(SettingsSchema.descriptor(for: MobileSettings.phoneFolderAccessPath))
        #expect(folders.defaultValue == .bool(true))
        #expect(folders.kind == .toggle)
        #expect(SettingsSchema.agentRefusedKeys["mobile.phoneFolderAccess"] == .userOnly)
    }

    @Test func eachKeyLoads() {
        let mobile = Self.parse([
            "terminalSizing": .string("priority"),
            "terminalSizingOrder": .array([.string("device:ABC-1"), .string("mac"), .string("mac"), .string("")]),
        ]).mobile
        #expect(mobile.terminalSizing == .priority)
        // In order, each token once, empty tokens dropped.
        #expect(mobile.terminalSizingOrder == ["device:ABC-1", "mac"])
        for mode in ["smallest", "mac", "latest", "priority"] {
            #expect(Self.parse(["terminalSizing": .string(mode)]).mobile.terminalSizing.rawValue == mode)
        }
    }

    @Test func aBadModeKeepsTheDefaultAndSaysWhy() {
        let snapshot = Self.parse(["terminalSizing": .string("largest")])
        #expect(snapshot.mobile.terminalSizing == .smallest)
        #expect(snapshot.diagnostics.contains { $0.path == "mobile.terminalSizing" })
    }

    @Test func theModeIsAChoiceOnTheMobilePageAndTheOrderIsHidden() throws {
        let mode = try #require(SettingsSchema.descriptor(for: MobileSettings.terminalSizingPath))
        #expect(mode.defaultValue == .string("smallest"))
        guard case .choice(let choices) = mode.kind else {
            Issue.record("mobile.terminalSizing is not a choice")
            return
        }
        #expect(choices.map(\.value) == ["smallest", "mac", "latest", "priority"])
        let order = try #require(SettingsSchema.descriptor(for: MobileSettings.terminalSizingOrderPath))
        #expect(order.defaultValue == .array([]))
        let handoff = try #require(SettingsSchema.descriptor(for: MobileSettings.siteDataHandoffPath))
        #expect(handoff.defaultValue == .bool(true))
        #expect(handoff.kind == .toggle)
        let mobile = try #require(SettingsPageLayout().categories().first { $0.spec.id == "mobile" })
        let rows = mobile.groups.flatMap(\.rows).filter { $0.hasPrefix("mobile.") }
        #expect(rows == ["mobile.allowIPhoneConnections", "mobile.siteDataHandoff", "mobile.phoneFolderAccess",
                         "mobile.phoneAlerts", "mobile.autoApprovePhones", "mobile.startFromPhone", "mobile.terminalSizing"])
        // Only the person (here or on the phone, through the daemon) changes it.
        #expect(SettingsSchema.agentRefusedKeys["mobile.siteDataHandoff"] == .userOnly)
        #expect(SettingsSchema.agentRefusedKeys["mobile.terminalSizing"] == .userOnly)
        #expect(SettingsSchema.agentRefusedKeys["mobile.terminalSizingOrder"] == .userOnly)
        #expect(SettingsSchema.agentRefusedKeys["mobile.phoneAlerts"] == .userOnly)
    }

    /// CMUX-2252: an agent's ask rings the phone only while the person is away, unless they choose always.
    @Test func phoneAlertsRingWhenAwayUnlessAlways() {
        #expect(Self.parse(nil).mobile.phoneAlerts == .whenAway)
        #expect(Self.parse(["phoneAlerts": .string("always")]).mobile.phoneAlerts == .always)
        let snapshot = Self.parse(["phoneAlerts": .string("never")])
        #expect(snapshot.mobile.phoneAlerts == .whenAway)
        #expect(snapshot.diagnostics.contains { $0.path == "mobile.phoneAlerts" })
    }
}
