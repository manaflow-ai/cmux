public import CmuxNextCompat
import Foundation

/// How much hidden content stays warm (architecture.md section 4): the one
/// memory budget of hidden GPU surfaces. A window keeps the workspaces it
/// showed most recently mounted (tree, panes, strips; `ParkedWorkspaceBudget`,
/// 32 per window), and its hidden terminal
/// surfaces, in the shown workspace's other tabs and in parked workspaces
/// alike, are kept in one LRU of `terminalCapacity` (`SurfaceLedger`); an
/// evicted one re-attaches with a daemon replay when its pane shows again.
/// Sized from physical memory and shrunk under memory pressure.
public struct WarmSetBudget: Hashable, Sendable {
    /// Hidden terminal surfaces kept beyond the visible ones (LRU).
    public var terminalCapacity: Int

    public init(terminalCapacity: Int) {
        self.terminalCapacity = max(0, terminalCapacity)
    }

    /// Cost of one warm hidden terminal surface in the app's footprint, with a
    /// margin. Measured 2026-11-02 on a 2x display (3024x1964 px), bench build,
    /// plain shells: about 32 MB per warm hidden terminal with the window at the
    /// full visible frame (1512x879 pt), about 18 MB at 70% (1058x615 pt); an
    /// evicted one keeps only its volatile last frame. 48 MB is the larger
    /// measurement plus 50%. A warm hidden terminal that prints also costs app
    /// CPU while hidden (about 1% each at 20 lines/s), so a larger warm set is
    /// not free in CPU either (SWITCH FRAMES SF-2, SF-5).
    public static let terminalCostBytes: UInt64 = 48 << 20

    /// 1/64 of physical memory for hidden terminal surfaces (8 to 24: the
    /// envelope the surfaces and the parked workspaces' panes had together
    /// before parked workspaces stopped having their own budget). Under a
    /// pressure warning 6; critical keeps only what shows.
    public static func forMemory(physicalBytes: UInt64, pressure: MemoryPressureLevel) -> WarmSetBudget {
        switch pressure {
        case .critical:
            return WarmSetBudget(terminalCapacity: 0)
        case .warning:
            return WarmSetBudget(terminalCapacity: 6)
        case .normal:
            if let cap = benchTerminalCap { return WarmSetBudget(terminalCapacity: cap) }
            return WarmSetBudget(terminalCapacity: min(24, max(8, Int((physicalBytes / 64) / terminalCostBytes))))
        }
    }

    /// Bench builds only: `CMUX_BENCH_WARM_TERMINALS=N` sets the normal-pressure capacity, so a host with
    /// a lot of RAM (warm set 24) can time the cold revisits a 16 GB Mac (warm set 8) gets (cmux#24569).
    static var benchTerminalCap: Int? {
        #if DEBUG || CMUX_BENCH_HOOKS
        return ProcessInfo.processInfo.environment["CMUX_BENCH_WARM_TERMINALS"].flatMap(Int.init).map { max(0, $0) }
        #else
        return nil
        #endif
    }

    public static func current(pressure: MemoryPressureLevel = .normal) -> WarmSetBudget {
        forMemory(physicalBytes: ProcessInfo.processInfo.physicalMemory, pressure: pressure)
    }

    public static let standard = current()
}
