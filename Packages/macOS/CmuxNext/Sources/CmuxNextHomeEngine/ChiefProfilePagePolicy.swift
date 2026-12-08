public import CmuxHomeCore
public import CmuxNextHomeModel
public import CmuxNextPages
public import CmuxNextSettings

/// Domain-package policy helpers for Home messaging visibility and `cmux.chief.profile.*`
/// page routes (`HomeTunables.multipleChiefs`, `HomeTunables.peopleMessaging`).
public struct ChiefProfilePagePolicy {
    public init() {}
    @MainActor
    public static func refuseIfDisabled(_ operation: String) throws {
        guard !HomeTunables.multipleChiefs.value else { return }
        if operation == "chief.profile.create" || operation == "chief.profile.adopt" {
            throw PageError.unavailable(HomeMessagingPolicy.multipleChiefsDisabledMessage)
        }
    }

    @MainActor
    public static func filter(_ value: CmuxNextSettings.JSONValue, operation: String) -> CmuxNextSettings.JSONValue {
        guard !HomeTunables.multipleChiefs.value else { return value }
        if operation == "chief.profile.get" { return stripChiefsTool(value) }
        guard operation == "chief.profile.list", var object = value.objectValue else { return value }
        if let chiefs = object["chiefs"]?.arrayValue {
            let single = chiefs.filter { entry in
                guard let map = entry.objectValue else { return false }
                return map["is_default"]?.boolValue == true || map["id"]?.stringValue == "agent_mux"
            }
            let kept = single.isEmpty ? Array(chiefs.prefix(1)) : single
            object["chiefs"] = .array(kept.map(stripChiefsTool))
        }
        object["can_create"] = .bool(false)
        return .object(object)
    }

    private static func stripChiefsTool(_ value: CmuxNextSettings.JSONValue) -> CmuxNextSettings.JSONValue {
        guard var map = value.objectValue, let tools = map["tools"]?.arrayValue else { return value }
        map["tools"] = .array(tools.filter { $0.stringValue != "chiefs" })
        return .object(map)
    }

    /// Whether `id` may be opened or targeted directly under the active messaging/multi-Chief toggles.
    public static func allowsConversation(_ id: ConversationID, rows: [InboxRow], visible: [InboxRow]) -> Bool {
        if HomeTunables.multipleChiefs.value && HomeTunables.peopleMessaging.value { return true }
        if rows.isEmpty { return true }
        return visible.contains { $0.id == id }
    }

    /// Applies archived-Chief hiding and the active Debug Settings messaging/multi-Chief toggles.
    public static func visibleRows(
        _ rows: [InboxRow],
        archived: Set<String>,
        me: ParticipantID?,
        mainChief: ConversationID?
    ) -> [InboxRow] {
        let active = HomeArchivedChiefs(archived, me: me).visible(rows)
        return HomeMessagingPolicy.visibleRows(active, mainChief: mainChief)
    }
}
