import Foundation
import os

/// What sends one sidebar document change: the remote, the change's idempotency key and its stamped ops.
typealias SidebarDocAsk = @MainActor (any SidebarDocRemote, String, Data?) async throws -> SidebarDocReply

/// The person's own moves, pins and unpins a sidebar document store sent and no ask answered. Each is their own
/// act, drawn in its own turn, so a daemon that is away or silent does not undo it: the change stays pending in the
/// mirror (the rows keep its look) and the next document load asks it again, in the order made, under the same
/// idempotency key. That is safe to send late: the daemon replays a change it committed under the key and never
/// applies it twice, and its reducer rebases a stale op on the document as it is (`sidebar_doc/stale.rs`: a gone
/// item drops out, a gone anchor falls back to the end of the list), so what is left to refuse is a change that is
/// impossible now, and that one shows as any refusal does. What ends a kept change: the daemon's answer, its
/// refusal, or `SidebarDocFolds.loadsAsked` loads that each asked it again with no answer (it then ends as an
/// unanswered change always did). Not kept: a change nobody here made, an undo or redo step, and every other
/// kind of change. user 2026-12-08, the app up before its session, on a fold: "Toggling a workspace group doesn't
/// work"; a pin, an unpin or a drop made in the same seconds went back when the session came up.
@MainActor
final class SidebarDocKept {
    /// One kept change: its idempotency key and what asks it again.
    private struct Change {
        var key: String
        var again: @MainActor () -> Void
    }

    /// The reducer ops of a hand act, and the ops the store sends in the same change with one: the adopt of a
    /// workspace the document does not place yet, and the space stamp of an item that enters Pinned.
    private static let acts: Set<String> = ["move", "pin", "unpin"]
    private static let riders: Set<String> = ["adopt", "item.update"]
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.doc")
    /// The changes waiting for the next load.
    private var waiting: [Change] = []
    /// The place of each change to keep in the order made, by key, from its send until its answer. The asks of two
    /// changes can give up in the other order (a closed connection fails its requests in no order).
    private var made: [String: Int] = [:]
    private var next = 0
    /// How many loads asked each change again, by key, until it is answered.
    private var loads: [String: Int] = [:]

    /// Whether `intent`, the person's own change going out now, is one to keep: a move, a pin or an unpin. One that
    /// is takes its place in the order made.
    func keeps(_ intent: SidebarMirrorIntent) -> Bool {
        guard let list = (try? JSONSerialization.jsonObject(with: intent.ops)) as? [[String: Any]] else { return false }
        let names = list.map { $0["op"] as? String ?? "" }
        guard names.contains(where: { Self.acts.contains($0) }), names.allSatisfy({ Self.acts.contains($0) || Self.riders.contains($0) }) else { return false }
        made[intent.idempotencyKey] = next
        next += 1
        return true
    }

    /// No ask for `key` was answered. True: the change is kept (nothing is said, its intent stays pending) and
    /// `again` runs after the next load. False: it is no change to keep (`keeps` false), or `loadsAsked` loads
    /// already asked it again.
    func unanswered(_ key: String, keeps: Bool, again: @escaping @MainActor () -> Void) -> Bool {
        let asked = loads[key, default: 0]
        guard keeps, asked < SidebarDocFolds.loadsAsked else {
            ended(key)
            return false
        }
        waiting.append(Change(key: key, again: again))
        Self.logger.notice("sidebar change \(key, privacy: .public) unanswered: kept, sent again after the next load (\(asked, privacy: .public) so far)")
        return true
    }

    /// `key` got its answer, a reply or a refusal, or is kept no longer: nothing of it is counted any more.
    func ended(_ key: String) {
        made[key] = nil
        loads[key] = nil
    }

    /// The document loaded: every kept change is asked again, in the order made.
    func loaded() {
        let order = made
        let again = waiting.sorted { order[$0.key, default: .max] < order[$1.key, default: .max] }
        waiting = []
        for change in again {
            loads[change.key, default: 0] += 1
            change.again()
        }
    }
}
