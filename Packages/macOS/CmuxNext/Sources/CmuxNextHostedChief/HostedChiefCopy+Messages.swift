import CmuxNextCompat
import CmuxNextDaemon
import CmuxNextHomeEngine
import Foundation

extension HostedChiefCopy {
    /// The local Chief conversation's messages as `conversation.import`
    /// messages of the Hosted Chief's main conversation (home-core import.ts):
    /// cmux-home-rules `chief_home.hosted_copy_import_messages` keeps only the local user's and the local
    /// Chief's messages, maps the local ids to the account's (exact string values only), numbers them from 1,
    /// keeps text and work parts (an attachment becomes a short text), writes times in the owner's form
    /// never going back, and drops references to a dropped message or part.
    nonisolated static func importMessages(_ local: [ConversationMessage], user: String, chief: String, localChief: String,
                                           now: Date = Date()) -> [[String: Any]] {
        guard let data = try? JSONCoders.encode(local), let messages = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let request: [String: Any] = ["messages": messages, "user": user, "chief": chief, "localChief": localChief, "now": now.timeIntervalSince1970]
        let reply = try? ChiefHomeRules().call("hosted_copy_import_messages", object: request)
        return reply?["messages"] as? [[String: Any]] ?? []
    }
}
