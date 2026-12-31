import CmuxNextHostedChief
import CmuxNextDaemon
import CmuxNextHomeModel
import Foundation

/// One old per-tag Chief as its build left it: the Chief conversation of the
/// tag's daemon store, the OptChat memory and the host's cursor.
nonisolated struct ChiefMigrationSource: Sendable, Equatable {
    /// Which messages are human, replies or already logged is cmux-home-rules
    /// `chief_home::migration` (`Message::is_human`, `is_reply`, `Source::is_logged`).
    typealias Message = HomeRules.MigrationMessage

    /// One OptChat log line.
    typealias LogEntry = HomeRules.MigrationLogEntry

    var name: String
    var muxHome: URL
    var conversationID: String?
    var conversationCreatedAt: String?
    var messages: [Message]
    var log: [LogEntry]
    /// Where `log` was read: the old JSONL memory, or an export of the SQLite one.
    var textDir: URL? = nil
    var loggedSeq: UInt64
    var hostConversation: String?

    /// The rules' `migration::Source`.
    var wire: HomeRules.MigrationSource {
        HomeRules.MigrationSource(name: name, conversationId: conversationID, messages: messages, log: log, loggedSeq: loggedSeq, hostConversation: hostConversation)
    }
}

/// How the old Chiefs merge into the Chief home (home-state-ownership.md
/// section 7): messages in time order with ids, authors, times and client ids
/// kept, duplicates dropped; the largest memory kept, and every human message
/// no memory holds appended to it, so the chat and the memory hold the same
/// human messages in the same order. The merge is cmux-home-rules
/// `chief_home.migration_plan`.
nonisolated struct ChiefMigrationPlan: Sendable, Equatable {
    /// `none` (the host starts an empty memory), `copy(source:)` (that source's memory, then
    /// `unlogged`) or `interleave` (every entry by time; summaries are rebuilt).
    typealias Memory = HomeRules.MigrationMemory
    typealias Item = HomeRules.MigrationItem

    var items: [Item]
    var duplicates: Int
    var memory: Memory
    /// Human messages no memory holds, in the order they are appended to it.
    var unlogged: [Item]
    /// How many unlogged messages moved after the memory's last message.
    var moved: Int

    static func make(_ sources: [ChiefMigrationSource]) throws -> ChiefMigrationPlan {
        let reply: HomeRules.MigrationPlanReply = try ChiefHomeRules().call("migration_plan",
                                                                           HomeRules.MigrationSourcesRequest(sources: sources.map(\.wire)))
        // The sources' own messages, so their parts stay exactly as read.
        let byID = sources.map { source in Dictionary(source.messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
        func item(_ wire: Item) -> Item {
            let own = byID.indices.contains(wire.source) ? byID[wire.source][wire.message.id] : nil
            return Item(source: wire.source, message: own ?? wire.message)
        }
        return ChiefMigrationPlan(items: reply.items.map(item), duplicates: reply.duplicates, memory: reply.memory,
                                  unlogged: reply.unlogged.map(item), moved: reply.moved)
    }

    /// What the owner imports, in order.
    var imports: [ConversationImportedMessage] {
        items.map { item in
            ConversationImportedMessage(id: item.message.id, clientMsgID: item.message.clientMsgId, author: item.message.author,
                                        parts: item.message.parts, createdAt: item.message.createdAt)
        }
    }
}
