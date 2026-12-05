public import Foundation

/// One side of a screen digest (ghostty-next `src/terminal/screen_digest.zig`): which screen is active, its grid,
/// the cursor in the active area and one hash per active row over codepoints, width markers and wrap flags. No
/// colors, styles or cursor style: the host's (`ghostty_terminal_screen_digest`) and this Mac's
/// (`ghostty_surface_screen_digest`) compare equal for the same bytes although the Mac applies its own colors.
public nonisolated struct TerminalScreenDigestScreen: Sendable, Equatable {
    public var version: UInt32
    public var alternate: Bool
    public var columns: Int
    public var rows: Int
    public var cursorX: Int
    public var cursorY: Int
    public var rowHashes: [UInt64]

    public init(version: UInt32, alternate: Bool, columns: Int, rows: Int, cursorX: Int, cursorY: Int,
                rowHashes: [UInt64]) {
        self.version = version
        self.alternate = alternate
        self.columns = columns
        self.rows = rows
        self.cursorX = cursorX
        self.cursorY = cursorY
        self.rowHashes = rowHashes
    }
}

/// Why a session asks its IO for a fresh snapshot (``TerminalIO/resyncRequested(reason:)``).
public nonisolated enum TerminalResyncReason: Sendable, Equatable {
    /// A local-history restore did not match the owner's history check.
    case localHistoryMismatch
    /// The mirror's screen differs from the owner's idle screen digest (``TerminalScreenDigestCheck``).
    case digestMismatch
}

/// The Mac mirror's drift probe (lane T7): compares this Mac's screen with the daemon's idle screen digest and
/// decides whether to ask for a fresh snapshot. Pure: the session reads both digests and acts on the decision.
///
/// - Equal digests: nothing to do; a repair in progress has converged.
/// - Different digests: one repair (a `digest_mismatch` snapshot request) per ``repairInterval`` per terminal.
/// - Still different at the first digest after a READY that followed a repair: the repair did not converge (or the
///   probe is wrong), so it gives up for the rest of the session. A false positive can never loop.
public nonisolated struct TerminalScreenDigestCheck: Sendable {
    /// At most one repair request per terminal in this interval.
    public static let repairInterval: Duration = .seconds(5)
    /// The differing row indexes a mismatch lists (the log line's cap).
    public static let listedRowsCap = 32

    /// How the two screens differ.
    public struct Mismatch: Sendable, Equatable {
        /// The first ``listedRowsCap`` differing row indexes, top to bottom. A row only one side has counts.
        public var rows: [Int]
        /// Every differing row, also past the cap.
        public var rowCount: Int
        public var gridDiffers: Bool
        public var screenDiffers: Bool
        public var cursorDiffers: Bool
    }

    public enum Decision: Sendable, Equatable {
        /// Equal screens.
        case match
        /// Different digest versions (a host or Ghostty of another build): nothing to compare.
        case incomparable
        /// Ask for a fresh snapshot now.
        case repair(Mismatch)
        /// Different, but a repair went out less than ``repairInterval`` ago.
        case rateLimited(Mismatch)
        /// Still different right after a repair's snapshot: log once, repair no more.
        case giveUp(Mismatch)
        /// An earlier give-up: this terminal is no longer repaired.
        case stopped
    }

    public private(set) var repairs = 0
    public private(set) var checks = 0
    public private(set) var gaveUp = false
    private var lastRepair: ContinuousClock.Instant?
    /// A repair went out and no equal digest followed yet.
    private var repairPending = false
    /// A READY reached the surface since that repair went out (restored or not).
    private var repairRestored = false

    public init() {}

    /// The differences between `mac` and `daemon`, nil when they are equal.
    public static func compare(mac: TerminalScreenDigestScreen, daemon: TerminalScreenDigestScreen) -> Mismatch? {
        var rows: [Int] = []
        var rowCount = 0
        for index in 0..<max(mac.rowHashes.count, daemon.rowHashes.count) {
            let ours = index < mac.rowHashes.count ? mac.rowHashes[index] : nil
            let theirs = index < daemon.rowHashes.count ? daemon.rowHashes[index] : nil
            guard ours != theirs else { continue }
            rowCount += 1
            if rows.count < listedRowsCap { rows.append(index) }
        }
        let mismatch = Mismatch(rows: rows, rowCount: rowCount,
                                gridDiffers: mac.columns != daemon.columns || mac.rows != daemon.rows,
                                screenDiffers: mac.alternate != daemon.alternate,
                                cursorDiffers: mac.cursorX != daemon.cursorX || mac.cursorY != daemon.cursorY)
        let differs = rowCount > 0 || mismatch.gridDiffers || mismatch.screenDiffers || mismatch.cursorDiffers
        return differs ? mismatch : nil
    }

    /// A READY snapshot reached the mirror (any READY: a repair's, a resize's, a reattach's), restored or not.
    public mutating func readyRestored() {
        if repairPending { repairRestored = true }
    }

    /// Decides what one idle digest calls for, at `now`.
    public mutating func decide(mac: TerminalScreenDigestScreen, daemon: TerminalScreenDigestScreen,
                                now: ContinuousClock.Instant) -> Decision {
        guard !gaveUp else { return .stopped }
        guard mac.version == daemon.version else { return .incomparable }
        checks += 1
        guard let mismatch = Self.compare(mac: mac, daemon: daemon) else {
            repairPending = false
            repairRestored = false
            return .match
        }
        if repairPending, repairRestored {
            gaveUp = true
            return .giveUp(mismatch)
        }
        if let lastRepair, now - lastRepair < Self.repairInterval { return .rateLimited(mismatch) }
        lastRepair = now
        repairPending = true
        repairRestored = false
        repairs += 1
        return .repair(mismatch)
    }
}
