import CmuxNextDaemon
import Foundation
internal import CmuxNextHomeModel

/// `HomeInboxSource`'s decisions on the wire of Rust's `inbox.source_*` ops (cmux-home-rules
/// `inbox/source.rs`): which owner events read the rows again, whether an owner reply is kept,
/// and what each pin, place, mark and mute edit shows and sends. Swift keeps the daemon calls.
nonisolated enum HomeInboxSourceRules {
    typealias Row = HomeInboxRequest.Row
    typealias Reply = HomeInboxRequest.Response

    /// `OwnerEvent`: the owner events the source reads.
    enum OwnerEvent: Encodable, Sendable {
        case conversationChanged
        case unknown(name: String)
        case cloud(String)

        private enum Key: String, CodingKey { case kind, name, cloud }

        func encode(to encoder: any Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            switch self {
            case .conversationChanged: try c.encode("conversationChanged", forKey: .kind)
            case .unknown(let name):
                try c.encode("unknown", forKey: .kind)
                try c.encode(name, forKey: .name)
            case .cloud(let cloud):
                try c.encode("cloud", forKey: .kind)
                try c.encode(cloud, forKey: .cloud)
            }
        }
    }

    /// `ConversationInboxOpRequest.Op` for one pin op.
    struct PinOp: Decodable, Sendable {
        var id: String
        var on: Bool
        var position: UInt64?
    }

    struct Edit: Decodable, Sendable {
        var rows: [Row]?
        var ops: [PinOp]
    }

    struct FlagEdit: Decodable, Sendable {
        var send: Bool
        var rows: [Row]?
    }

    private struct Refresh: Encodable { var isCloud: Bool; var event: OwnerEvent }
    private struct Accept: Encodable { var reply: Reply; var last: Reply?; var pendingWrites: Int }
    private struct Accepted: Decodable { var reply: Reply? }
    private struct Pin: Encodable { var rows: [Row]?; var id: String; var on: Bool; var now: UInt64 }
    private struct Position: Codable { var id: String; var position: UInt64 }
    private struct Place: Encodable { var rows: [Row]?; var positions: [Position] }
    private struct Adopt: Encodable { var ids: [String]; var base: UInt64 }
    private struct Flag: Encodable { var isCloud: Bool; var rows: [Row]?; var id: String; var on: Bool }

    private static func sourceRule<In: Encodable, Out: Decodable>(_ name: String, _ input: In, fallback: Out) -> Out {
        do {
            return try HomeRules.call("inbox.source_\(name)", input)
        } catch {
            assertionFailure(String(describing: error))
            return fallback
        }
    }

    static func refreshes(isCloud: Bool, _ event: OwnerEvent) -> Bool {
        sourceRule("refresh_on", Refresh(isCloud: isCloud, event: event), fallback: false)
    }

    /// The reply to keep, or nil while an edit is unanswered.
    static func accept(_ reply: Reply, last: Reply?, pendingWrites: Int) -> Reply? {
        sourceRule("accept", Accept(reply: reply, last: last, pendingWrites: pendingWrites), fallback: Accepted(reply: nil)).reply
    }

    static func pin(rows: [Row]?, _ id: String, on: Bool, now: UInt64) -> Edit {
        sourceRule("pin", Pin(rows: rows, id: id, on: on, now: now), fallback: Edit(rows: rows, ops: []))
    }

    static func place(rows: [Row]?, _ positions: [(id: String, position: UInt64)]) -> Edit {
        sourceRule("place", Place(rows: rows, positions: positions.map { Position(id: $0.id, position: $0.position) }),
             fallback: Edit(rows: rows, ops: []))
    }

    static func adopt(_ ids: [String], base: UInt64) -> [(id: String, position: UInt64)] {
        let positions: [Position] = sourceRule("adopt_positions", Adopt(ids: ids, base: base), fallback: [])
        return positions.map { (id: $0.id, position: $0.position) }
    }

    static func markUnread(rows: [Row]?, _ id: String, on: Bool) -> FlagEdit {
        sourceRule("mark_unread", Flag(isCloud: false, rows: rows, id: id, on: on), fallback: FlagEdit(send: false, rows: rows))
    }

    static func mute(isCloud: Bool, rows: [Row]?, _ id: String, on: Bool) -> FlagEdit {
        sourceRule("mute", Flag(isCloud: isCloud, rows: rows, id: id, on: on), fallback: FlagEdit(send: false, rows: rows))
    }

    static func canMute(isCloud: Bool, rows: [Row]?, _ id: String) -> Bool {
        sourceRule("can_mute", Flag(isCloud: isCloud, rows: rows, id: id, on: false), fallback: false)
    }
}
