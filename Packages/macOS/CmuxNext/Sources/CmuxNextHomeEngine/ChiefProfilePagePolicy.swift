public import CmuxHomeCore
public import CmuxNextHomeModel
public import CmuxNextPages
public import CmuxNextSettings

/// Domain-package policy helpers for Home messaging visibility and `cmux.chief.profile.*`
/// page routes (`HomeTunables.multipleChiefs`, `HomeTunables.peopleMessaging`).
public enum ChiefProfilePagePolicy {
    @MainActor
    public static func refuseIfDisabled(_ operation: String) throws {
        guard !HomeTunables.multipleChiefs.value else { return }
        if operation == "chief.profile.create" || operation == "chief.profile.adopt" {
            throw PageError.unavailable(HomeMessagingPolicy.multipleChiefsDisabledMessage)
        }
    }

    @MainActor
    public static func filter(_ value: CmuxNextSettings.JSONValue, operation: String) -> CmuxNextSettings.JSONValue {
        guard !HomeTunables.multipleChiefs.value, operation == "chief.profile.list" else { return value }
        guard var object = value.objectValue else { return value }
        if let chiefs = object["chiefs"]?.arrayValue {
            let single = chiefs.filter { entry in
                guard let map = entry.objectValue else { return false }
                return map["is_default"]?.boolValue == true || map["id"]?.stringValue == "agent_mux"
            }
            object["chiefs"] = .array(single.isEmpty ? Array(chiefs.prefix(1)) : single)
        }
        object["can_create"] = .bool(false)
        return .object(object)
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
