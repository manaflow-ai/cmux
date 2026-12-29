import CmuxNextActions
import CmuxNextDaemon
import Foundation

/// Invite People (plan teammate-invites, design chat-multiplayer.md 2): a cmux account joins a chat
/// after signing in, as a viewer or a talker whose every message waits for the owner. The palette's
/// Invite People to Chat…, the tab menu's Invite People… (both open the Invite People sheet),
/// `cmux share invite` and its MCP tool run `agent.share.invite`; `cmux share uninvite` and its tool
/// run `agent.share.uninvite`. The daemon keeps the invitees on a share and finds or makes the
/// chat's invite share itself (`agent-session-share-invite-chat`, `-uninvite`); this asks the owner
/// when a run they did not start invites someone.
extension AgentShareActions {
    func bindInvites(into registry: ActionRegistry) {
        let host = host
        registry.bindEffect(Self.invite, effect: { invocation in
            let chat: AgentShareChat
            switch Self.chat(invocation, host: host) {
            case .success(let found): chat = found
            case .failure(let refusal): return Self.refused(refusal, registry)
            }
            // The owner's install token goes only to this Mac's daemon or the owner's own Cloud
            // machine (a new share needs it; the Cloud owner is checked on its link in the work).
            guard chat.shareable else { return .refused(AgentShareStrings.notThisMac) }
            guard let role = AgentShareInvites.role(invocation["role"]?.stringValue) else { return .refused(AgentShareStrings.badRole) }
            guard let account = Self.argument(invocation, "account") else {
                // The palette's Invite People to Chat… and the tab menu's Invite People… name nobody: the
                // owner's own run opens the sheet; an agent or script must name the account.
                guard Self.ownerStarted(invocation) else { return .refused(AgentShareStrings.needsAccount) }
                host.shareShowInvites(Self.inviteSheet(chat, role: role, host: host))
                return .done
            }
            let ttl: UInt64?
            do { ttl = try AgentShareArguments.ttl(invocation["ttl"]?.stringValue) } catch { return .refused(AgentShareStrings.badTTL) }
            let person = Self.ownerStarted(invocation)
            let ask = AgentShareConsentAsk(chat: chat.title, ttlSecs: nil, uses: nil, invite: .init(account: account, role: role))
            return Self.answer(registry) {
                // An invite opens the chat's whole transcript to an account: only the owner's yes
                // makes one (#30263), asked before any share or token exists.
                if !person, !(await host.shareAskOwner(ask)) { throw AgentShareDeclined(invite: true) }
                let result = try await Self.inviteWork(chat, account: account, role: role, ttl: ttl, host: host)
                if person { host.shareNotice(AgentShareStrings.invited(AgentShareInvites.text(result["account"]) ?? account, role: role)) }
                return result
            }
        })
        registry.bindEffect(Self.uninvite, effect: { invocation in
            guard let account = Self.argument(invocation, "account") else { return .refused(AgentShareStrings.needsAccount) }
            let shareID = Self.argument(invocation, "shareId")
            var chat: AgentShareChat?
            if shareID == nil {
                switch Self.chat(invocation, host: host) {
                case .success(let found) where !found.shareable: return .refused(AgentShareStrings.notThisMac)
                case .success(let found): chat = found
                case .failure(let refusal): return Self.refused(refusal, registry)
                }
            }
            let connection = chat?.connection ?? host.shareLocalConnection
            return Self.answer(registry) {
                try await Self.uninviteWork(account: account, shareID: shareID, chat: chat, connection: connection)
            }
        })
        // Only a started agent chat's tab offers Invite People…, as with Share with Guest….
        ActionTargetVisibility.hide(Self.invite, in: registry) { invocation in
            guard let target = invocation.target, target.kind == .tab else { return false }
            return host.shareTab(id: target.id).flatMap(AgentShareChat.session(of:)) == nil
        }
    }
}

extension AgentShareActions {
    /// An invite's work, for the op and the sheet alike: one daemon call puts the account on the chat's
    /// invite share, which the daemon makes in the same step when the chat has none (and leaves none
    /// behind when it refuses). The caller has the owner's consent already.
    static func inviteWork(_ chat: AgentShareChat, account: String, role: String, ttl: UInt64?,
                           host: any AgentShareHost) async throws -> [String: ActionResultValue] {
        try await chat.requireCloudOwner()
        let connection = try Self.connected(chat.connection)
        var request = AgentSessionShareInviteChatRequest(surface: chat.surface, session: chat.session, account: account, role: role,
                                                         ttlSecs: ttl, createId: UUID().uuidString)
        do {
            return AgentShareResults.ended(try await Self.inviteChat(request, on: connection))
        } catch DaemonError.command(_, _, "share.needs_sign_in"?, _, _) {
            // Only a share the daemon must make in its hosted room spends the owner's token: minted
            // now, from the API that room takes (cmux#31372), for the same invite again.
            let room = try? await connection.request(AgentSessionShareRoomRequest())
            request.ownerToken = await host.shareOwnerToken(api: room?.ownerApi.flatMap { URL(string: $0) })
            return AgentShareResults.ended(try await Self.inviteChat(request, on: connection))
        }
    }

    /// One `agent-session-share-invite-chat`, given the room's provisioning time, as a create is.
    private static func inviteChat(_ request: AgentSessionShareInviteChatRequest, on connection: DaemonConnection) async throws -> JSONValue {
        do {
            return try await connection.request(request, timeout: Self.createDeadline)
        } catch DaemonError.command(_, _, "share.bad_request"?, _, _) {
            // The terms are checked here first (role, --ttl), so the daemon's refusal is the account's shape.
            throw AgentShareBadAccount()
        }
    }

    /// An uninvite's work, for the op and the sheet: the account leaves `shareID`, or every share of
    /// `chat` that still invites it.
    static func uninviteWork(account: String, shareID: String?, chat: AgentShareChat?,
                             connection: DaemonConnection?) async throws -> [String: ActionResultValue] {
        let connection = try Self.connected(connection)
        var shares = [String]()
        if let shareID {
            shares = [shareID]
        } else if let chat {
            let listed = try await connection.request(AgentSessionShareListRequest(surface: chat.surface))
            shares = AgentShareInvites.sharesInviting(account, of: chat.session, in: listed.shares)
        }
        guard !shares.isEmpty else { throw AgentShareNotInvited(account: account) }
        var removed = account
        for share in shares {
            let reply = try await connection.request(AgentSessionShareUninviteRequest(shareId: share, account: account))
            removed = AgentShareInvites.text(AgentShareResults.ended(reply)["account"]) ?? removed
        }
        return ["account": .string(removed), "state": .string("removed"), "share_ids": .array(shares.map(ActionResultValue.string))]
    }

    /// The Invite People sheet's model for `chat`, wired to the same work as the op. The sheet is the
    /// owner's own: what they do in it needs no consent sheet.
    static func inviteSheet(_ chat: AgentShareChat, role: String, host: any AgentShareHost) -> AgentShareInviteSheetModel {
        AgentShareInviteSheetModel(chat: chat.title, session: chat.session, role: role, work: AgentShareInviteSheetModel.Work(
            list: { try await Self.connected(chat.connection).request(AgentSessionShareListRequest(surface: chat.surface)).shares },
            invite: { account, role in _ = try await Self.inviteWork(chat, account: account, role: role, ttl: nil, host: host) },
            remove: { account in _ = try await Self.uninviteWork(account: account, shareID: nil, chat: chat, connection: chat.connection) },
            copy: { host.shareCopy($0) },
            changes: { host.shareChanges($0) }
        ))
    }
}

/// The choices an invite run makes from the chat's shares.
enum AgentShareInvites {
    /// `--role`: `talk` when absent, `view`, `talk` or `drive` (any case); nil for anything else.
    static func role(_ text: String?) -> String? {
        guard let text else { return "talk" }
        let fast: String?? = text.utf8.withContiguousStorageIfAvailable { buf -> String?? in
            var s = 0
            var e = buf.count
            while s < e {
                let b = buf[s]
                if b >= 0x80 { return nil }
                if b != 0x20 && b != 0x09 { break }
                s += 1
            }
            while e > s {
                let b = buf[e - 1]
                if b >= 0x80 { return nil }
                if b != 0x20 && b != 0x09 { break }
                e -= 1
            }
            let len = e - s
            if len == 0 { return .some("talk") }
            if len == 4 {
                let b0 = buf[s], b1 = buf[s + 1], b2 = buf[s + 2], b3 = buf[s + 3]
                if (b0 | b1 | b2 | b3) >= 0x80 { return nil }
                let f0 = (b0 &- 0x41) < 26 ? (b0 | 0x20) : b0
                let f1 = (b1 &- 0x41) < 26 ? (b1 | 0x20) : b1
                let f2 = (b2 &- 0x41) < 26 ? (b2 | 0x20) : b2
                let f3 = (b3 &- 0x41) < 26 ? (b3 | 0x20) : b3
                if f0 == 0x76 && f1 == 0x69 && f2 == 0x65 && f3 == 0x77 { return .some("view") }
                if f0 == 0x74 && f1 == 0x61 && f2 == 0x6C && f3 == 0x6B { return .some("talk") }
                return .some(nil)
            }
            if len == 5 {
                let b0 = buf[s], b1 = buf[s + 1], b2 = buf[s + 2], b3 = buf[s + 3], b4 = buf[s + 4]
                if (b0 | b1 | b2 | b3 | b4) >= 0x80 { return nil }
                let f0 = (b0 &- 0x41) < 26 ? (b0 | 0x20) : b0
                let f1 = (b1 &- 0x41) < 26 ? (b1 | 0x20) : b1
                let f2 = (b2 &- 0x41) < 26 ? (b2 | 0x20) : b2
                let f3 = (b3 &- 0x41) < 26 ? (b3 | 0x20) : b3
                let f4 = (b4 &- 0x41) < 26 ? (b4 | 0x20) : b4
                if f0 == 0x64 && f1 == 0x72 && f2 == 0x69 && f3 == 0x76 && f4 == 0x65 { return .some("drive") }
                return .some(nil)
            }
            for i in s..<e where buf[i] >= 0x80 { return nil }
            return .some(nil)
        } ?? nil
        if let fast { return fast }
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        guard !trimmed.isEmpty else { return "talk" }
        return trimmed == "view" || trimmed == "talk" || trimmed == "drive" ? trimmed : nil
    }

    static func text(_ value: ActionResultValue?) -> String? {
        guard case .string(let text)? = value else { return nil }
        return text
    }

    /// An account as the daemon compares it (trimmed, lowercased).
    static func normal(_ account: String) -> String {
        let fast: String? = account.utf8.withContiguousStorageIfAvailable { buf -> String? in
            var s = 0
            var e = buf.count
            while s < e {
                let b = buf[s]
                if b >= 0x80 { return nil }
                if b != 0x20 && !(b >= 0x09 && b <= 0x0D) { break }
                s += 1
            }
            while e > s {
                let b = buf[e - 1]
                if b >= 0x80 { return nil }
                if b != 0x20 && !(b >= 0x09 && b <= 0x0D) { break }
                e -= 1
            }
            if s == e { return "" }
            var hasUpper = false
            for i in s..<e {
                let b = buf[i]
                if b >= 0x80 { return nil }
                if (b &- 0x41) < 26 { hasUpper = true }
            }
            if !hasUpper {
                if s == 0 && e == buf.count { return account }
                return String(decoding: UnsafeBufferPointer(rebasing: buf[s..<e]), as: UTF8.self)
            }
            let len = e - s
            return String(unsafeUninitializedCapacity: len) { out in
                for i in 0..<len {
                    let b = buf[s + i]
                    out[i] = (b &- 0x41) < 26 ? (b | 0x20) : b
                }
                return len
            }
        } ?? nil
        return fast ?? account.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The link of the share new invites to `session`'s chat go on: the newest live share that already
    /// has invitees (the daemon's `-invite-chat` picks the same). A guest link without any is left to
    /// its link. Nil with none, or while that share has no room.
    static func inviteLink(of session: String, in shares: [AgentSessionShare]) -> String? {
        var best: AgentSessionShare?
        for share in shares where share.session == session && share.isLive && !share.invitees.isEmpty {
            if let current = best, !(current.createdAt < share.createdAt) { continue }
            best = share
        }
        return best?.inviteUrl
    }

    /// Every share of `session`'s chat on which `account` is still invited.
    static func sharesInviting(_ account: String, of session: String, in shares: [AgentSessionShare]) -> [String] {
        let account = normal(account)
        var result: [String] = []
        for share in shares where share.session == session {
            if share.invitees.contains(where: { $0.isInvited && $0.account == account }) {
                result.append(share.shareId)
            }
        }
        return result
    }
}

/// The daemon refused the invite's account: not an email address or an `@handle`.
struct AgentShareBadAccount: Error, Equatable {}

extension AgentShareInvites {
    /// The sheet's people: every account still invited on a live share of `session`'s chat, once
    /// each (its latest invite), oldest first, and whether a device of it is in the chat now.
    static func rows(of session: String, in shares: [AgentSessionShare]) -> [AgentShareInviteSheetModel.Row] {
        var latest: [String: AgentSessionShareInvitee] = [:]
        var joined: Set<String> = []
        for share in shares where share.session == session && share.isLive {
            for invitee in share.invitees where invitee.isInvited {
                if let seen = latest[invitee.account], seen.invitedAt >= invitee.invitedAt { continue }
                latest[invitee.account] = invitee
            }
            for guest in share.guests where guest.state == "active" {
                if let account = guest.account { joined.insert(account) }
            }
        }
        guard !latest.isEmpty else { return [] }
        var sorted = Array(latest.values)
        sorted.sort { ($0.invitedAt, $0.account) < ($1.invitedAt, $1.account) }
        var rows: [AgentShareInviteSheetModel.Row] = []
        rows.reserveCapacity(sorted.count)
        for invitee in sorted {
            rows.append(AgentShareInviteSheetModel.Row(
                account: invitee.account, role: invitee.role, joined: joined.contains(invitee.account)
            ))
        }
        return rows
    }
}

/// `share uninvite` named an account no share of the chat invites.
struct AgentShareNotInvited: Error, Equatable {
    var account: String
}
