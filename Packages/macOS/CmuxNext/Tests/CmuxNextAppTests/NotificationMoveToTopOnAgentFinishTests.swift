import CmuxNextDesign
import CmuxNextSettings
import Testing

/// `notifications.attention.moveToTop` is the one setting that moves a notified workspace to the
/// top of the sidebar; an agent's finished turn is a notification like the others. The hidden
/// duplicate `notifications.attention.moveToTopOnAgentFinish` (cmux#31513) folded into it (Leo
/// approved the Keyboard and Notifications settings proposal, 2026-12-08: "Go"): its stored value
/// applies while `moveToTop` is unset, and a set `moveToTop` wins.
struct NotificationMoveToTopOnAgentFinishTests {
    static func attention(_ members: [String: CmuxNextSettings.JSONValue]) -> AttentionSettings {
        let root: CmuxNextSettings.JSONValue = .object(["notifications": .object(["attention": .object(members)])])
        return CmuxConfigSnapshot.parse(root, validDensities: [], validMetrics: []).attention
    }

    /// The user, 2026-11-09: "we should move workspaces that have notifications to top like imessage
    /// (if it is off, we need to make it on by default)".
    @Test func everyNotificationMovesItsWorkspaceByDefaultAndTheSettingTurnsItOff() throws {
        #expect(Self.attention([:]).movesToTop, "a default sidebar did not move a notified workspace to the top")
        #expect(AttentionSettings().movesToTop, "AttentionSettings() does not move on a notification")
        let row = try #require(SettingsSchema.descriptor(for: ["notifications", "attention", "moveToTop"]), "no settings row")
        #expect(row.defaultValue == .bool(true))
        #expect(!Self.attention(["moveToTop": .bool(false)]).movesToTop, "moveToTop false still reordered the sidebar")
    }

    @Test func theOldKeysStoredValueAppliesWhileMoveToTopIsUnset() {
        #expect(!Self.attention(["moveToTopOnAgentFinish": .bool(false)]).movesToTop)
        #expect(Self.attention(["moveToTopOnAgentFinish": .bool(true)]).movesToTop)
        #expect(Self.attention(["moveToTop": .bool(true), "moveToTopOnAgentFinish": .bool(false)]).movesToTop, "a set moveToTop wins")
        #expect(!Self.attention(["moveToTop": .bool(false), "moveToTopOnAgentFinish": .bool(true)]).movesToTop, "a set moveToTop wins")
    }

    @Test func theOldKeyIsNoSettingsRow() {
        #expect(SettingsSchema.descriptor(for: ["notifications", "attention", "moveToTopOnAgentFinish"]) == nil)
        #expect(SettingsSchema.retiredKeys["notifications.attention.moveToTopOnAgentFinish"] != nil)
    }
}
