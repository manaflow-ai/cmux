import Foundation

extension DevSwitch {
    /// How the composer takes its place when a chat opens on its history. `off`: it collapses
    /// at once only if the history batch is the newest event when SwiftUI next evaluates (the
    /// `.historyLoading(false)` or `.status` that follows it clears that, and the composer's
    /// collapse then eases over the transcript). `latch`: the first turns' arrival in a replayed
    /// batch is remembered until the composer reads it, so it collapses at once either way.
    public static let chatOpen = DevSwitch("chat.open", title: "Chat Open Composer", default: "off", [
        "off": "Off (collapses at once only when the batch is the newest event)",
        "latch": "Latch (collapses at once whenever the history opened the chat)",
    ])
}
