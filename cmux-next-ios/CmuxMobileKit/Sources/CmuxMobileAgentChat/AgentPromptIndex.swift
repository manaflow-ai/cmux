import Foundation

/// One turn of a chat as the Mac's prompt index lists it (`_acpmux/events` with `promptIndex`):
/// the seq of the prompt that opened the turn, the turn's id, and the start of the prompt's text.
public struct AgentPromptEntry: Sendable, Equatable {
    public var seq: Int
    public var turnID: String
    public var text: String

    public init(seq: Int, turnID: String, text: String) {
        self.seq = seq
        self.turnID = turnID
        self.text = text
    }
}

/// Every turn of a chat, oldest first, from the Mac's prompt index: the chat's exact length in
/// turns and where each turn starts in the Mac's log, read once (`AgentSessionSource.promptIndex`)
/// for the scroll indicator (`ChatIndicatorMode.index`). Turns this phone has read are known
/// anyway; what the index adds is the number of turns the Mac still has before the oldest of them,
/// and the start of each, which the indicator's label reads while the finger is on it.
///
/// A steered message is part of the turn it was sent into, so it has no entry. A retry the Mac
/// started by itself (`auto_resume`) cannot be told from another agent's prompt in the index, so
/// it counts as a turn: the count is exact up to the retries before the oldest turn read.
public struct AgentPromptIndex: Sendable, Equatable {
    /// The turns, oldest first, by seq.
    public let entries: [AgentPromptEntry]

    public init(entries: [AgentPromptEntry]) {
        self.entries = entries
    }

    /// The most turns an index holds: past it the chat's length stays an estimate (the memory a
    /// chat this long costs is bounded, and its indicator is the estimate's, as it was).
    public static let limit = 40_000

    public var count: Int { entries.count }

    /// How many turns start before seq `seq`: with the oldest record this phone has read, the
    /// turns the Mac still has that it has not sent (the turn the records before the oldest prompt
    /// read belong to starts before them, so it is one of these).
    public func turns(before seq: Int) -> Int {
        var low = 0, high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if entries[mid].seq < seq { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// The turn `ordinal` places from the chat's first (0), kept inside the chat.
    public func entry(at ordinal: Int) -> AgentPromptEntry? {
        guard !entries.isEmpty else { return nil }
        return entries[min(max(ordinal, 0), entries.count - 1)]
    }
}
