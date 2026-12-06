import Foundation

/// A control connection's bookkeeping for full-history seeds.
struct RemoteTmuxFullHistorySeedState {
    /// The most history bytes one seed keeps; older rows past it are dropped.
    var byteBudget = RemoteTmuxControlConnection.maximumFullHistoryBytes
    /// A painted seed's row counts, handed from the seed's end to its tracked
    /// completion (see ``RemoteTmuxControlConnection/resolveFullHistorySeed(_:painted:)``).
    var painted: [UUID: RemoteTmuxPaintedFullHistory] = [:]
    /// Seeds handed to the consumer and not yet settled, by seed id. Each settles as painted
    /// when it reaches the surface, or fails when the consumer drops it (see
    /// ``RemoteTmuxControlConnection/settlePaneSeedDelivery(_:painted:)``).
    var delivering: [UUID: Delivery] = [:]

    /// A full-history seed the consumer has been handed.
    struct Delivery {
        let paneId: Int
        let painted: RemoteTmuxPaintedFullHistory
        /// Set when the consumer queued the seed until its surface reaches the pane's grid,
        /// so the seed settles only when the consumer reports it.
        var isHeld = false
    }
}

/// What a painted full-history seed held.
struct RemoteTmuxPaintedFullHistory: Equatable {
    /// History rows painted above the screen.
    let historyRows: Int
    /// Oldest rows left out to stay within the byte budget.
    let droppedRows: Int
    /// Whether the oldest history chunk came back full, so rows that scrolled into
    /// history after the load was planned may lie past it.
    var mayHaveMissedOlderRows = false
    /// Whether the pane was on the alternate screen when tmux ran the load's queue, so
    /// only its screen was painted.
    var onAlternateScreen = false
}
