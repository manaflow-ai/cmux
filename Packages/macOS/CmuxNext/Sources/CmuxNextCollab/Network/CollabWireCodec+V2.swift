public import Foundation

/// Additive v2 & Section 9 decoding helpers (`contract.md` §8–9).
///
/// Primary Section 9 format represents `chief_context` as `String | null` and threads with `subject` (falling back
/// cleanly to legacy object `chief_context` or `title` when present).
nonisolated enum CollabWireV2Decoder {
    static func decodeChannel(_ obj: [String: Any], workspaceID: String, projectID: String? = nil) throws -> CollabChannel {
        guard let id = obj["channel_id"] as? String,
              let name = obj["name"] as? String else {
            throw CollabError.transport("Channel row missing channel_id or name.")
        }
        let resolvedProjectID = projectID ?? (obj["project_id"] as? String)
        let createdAt = (obj["created_at"] as? String).flatMap(CollabWireCodec.parseDate)
        let kind = (obj["kind"] as? String).flatMap(CollabChannel.Kind.init(rawValue:)) ?? .project
        let linked = (obj["linked_workspace_ids"] as? [String])?.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let unread = intValue(obj["unread_count"]) ?? 0
        let threads = (obj["threads"] as? [[String: Any]] ?? []).compactMap { decodeThread($0, channelID: id) }
        let (chiefLabel, chiefContext) = try decodeChiefContextField(
            obj["chief_context"],
            channelName: name,
            workspaceID: workspaceID,
            channelID: id,
            linkedWorkspaceIDs: linked ?? (workspaceID.isEmpty ? [] : [workspaceID])
        )
        return CollabChannel(
            id: id,
            projectID: resolvedProjectID,
            workspaceID: workspaceID,
            name: name,
            kind: kind,
            linkedWorkspaceIDs: linked,
            threads: threads,
            chiefContextLabel: chiefLabel,
            chiefContext: chiefContext,
            createdAt: createdAt,
            unreadCount: max(0, unread)
        )
    }

    static func decodeThread(_ obj: [String: Any], channelID: String) -> CollabThreadSummary? {
        guard let id = obj["thread_id"] as? String, !id.isEmpty else { return nil }
        // Section 9 primary field is `subject`; fall back to `title` for Section 8 compatibility.
        let rawTitle = (obj["subject"] as? String) ?? (obj["title"] as? String)
        guard let title = rawTitle, !title.isEmpty else { return nil }
        return CollabThreadSummary(
            id: id,
            channelID: channelID,
            title: title,
            parentEventID: obj["parent_event_id"] as? String,
            replyCount: max(0, intValue(obj["reply_count"]) ?? 0),
            unreadCount: max(0, intValue(obj["unread_count"]) ?? 0),
            lastActivityAt: ((obj["last_activity_at"] as? String) ?? (obj["created_at"] as? String)).flatMap(CollabWireCodec.parseDate)
        )
    }

    /// Decodes Section 9 primary `chief_context: String | null`, with graceful legacy object compatibility.
    static func decodeChiefContextField(
        _ raw: Any?,
        channelName: String,
        workspaceID: String,
        channelID: String,
        linkedWorkspaceIDs: [String]
    ) throws -> (label: String?, context: CollabChannelChiefContext?) {
        guard let raw, !(raw is NSNull) else {
            return (nil, nil)
        }
        if let label = raw as? String {
            let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return (nil, nil) }
            let ctx = CollabChannelChiefContext.fromOpaqueLabel(trimmed, channelName: channelName, linkedWorkspaceIDs: linkedWorkspaceIDs)
            return (trimmed, ctx)
        }
        if let dict = raw as? [String: Any] {
            let contextID = (dict["context_id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "chief_ctx_\(workspaceID)_\(channelID)"
            let displayName = (dict["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Chief (#\(channelName))"
            let summary = (dict["scope_summary"] as? String) ?? "Channel-scoped Chief context."
            let status = (dict["status"] as? String).flatMap(CollabChannelChiefContext.Status.init(rawValue:)) ?? .idle
            let linked = (dict["linked_workspace_ids"] as? [String]) ?? linkedWorkspaceIDs
            let updated = (dict["last_updated_at"] as? String).flatMap(CollabWireCodec.parseDate)
            let ctx = CollabChannelChiefContext(
                contextID: contextID,
                displayName: displayName,
                scopeSummary: summary,
                status: status,
                linkedWorkspaceIDs: linked,
                lastUpdatedAt: updated
            )
            return (contextID, ctx)
        }
        throw CollabError.transport("Invalid chief_context field: expected string, null, or metadata object.")
    }

    /// Parses an opaque `chief_context` field on a Section 9 project (`String | null`).
    static func decodeOpaqueChiefLabel(_ raw: Any?) throws -> String? {
        guard let raw, !(raw is NSNull) else { return nil }
        guard let str = raw as? String else {
            throw CollabError.transport("Project chief_context must be string or null.")
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        return nil
    }
}
