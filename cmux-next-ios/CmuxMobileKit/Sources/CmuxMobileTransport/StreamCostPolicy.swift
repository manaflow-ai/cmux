import Foundation
#if canImport(Network)
import Network
#endif

/// What the route out costs, from `NWPath`: `isExpensive` (cellular, a personal hotspot) and
/// `isConstrained` (Low Data Mode). A phone on cellular streamed the Mac's screen and the remote
/// browser at 60 fps and full width with no cap at all; Leo's cmux INTERNAL used ~40 GB of
/// cellular data (2026-11-30).
public struct NetworkCost: Equatable, Sendable {
    public var isExpensive: Bool
    public var isConstrained: Bool

    public init(isExpensive: Bool, isConstrained: Bool) {
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
    }

    public static let free = NetworkCost(isExpensive: false, isConstrained: false)
}

/// The most a video stream (Mac screen share, remote browser, simulator, cloud desktop) may ask
/// the sender for. `maxWidth` nil means the source's own width.
public struct StreamCaps: Equatable, Sendable {
    public var maxFps: Int
    public var maxWidth: Int?

    public init(maxFps: Int, maxWidth: Int?) {
        self.maxFps = maxFps
        self.maxWidth = maxWidth
    }
}

/// Picks a stream's caps from the path's cost. Low Data Mode always gets the smallest caps;
/// cellular gets a middle cap unless the person turned on full quality on cellular (Settings,
/// default off, so full quality is Wi-Fi only).
public enum StreamCostPolicy {
    public static let full = StreamCaps(maxFps: 60, maxWidth: nil)
    public static let expensive = StreamCaps(maxFps: 15, maxWidth: 1280)
    public static let constrained = StreamCaps(maxFps: 5, maxWidth: 960)

    /// `UserDefaults` key of the Settings switch "Full quality video on cellular".
    public static let fullQualityOnCellularKey = "cmux.streams.fullQualityOnCellular"

    public static func caps(for cost: NetworkCost, fullQualityOnCellular: Bool) -> StreamCaps {
        if cost.isConstrained { return constrained }
        if cost.isExpensive, !fullQualityOnCellular { return expensive }
        return full
    }

    /// The caps for a stream opening now, on the current path and setting.
    public static func current(defaults: UserDefaults = .standard) -> StreamCaps {
        caps(for: NetworkCostMonitor.shared.cost,
             fullQualityOnCellular: defaults.bool(forKey: fullQualityOnCellularKey))
    }
}

/// The current path's cost, kept by one `NWPathMonitor` for the app's life. Read when a stream
/// opens; a stream already open keeps its caps until it reopens.
public final class NetworkCostMonitor: @unchecked Sendable {
    public static let shared = NetworkCostMonitor()

    private let lock = NSLock()
    private var current = NetworkCost.free
    #if canImport(Network)
    private let monitor = NWPathMonitor()
    #endif

    private init() {
        #if canImport(Network)
        monitor.pathUpdateHandler = { [weak self] path in
            self?.set(NetworkCost(isExpensive: path.isExpensive, isConstrained: path.isConstrained))
        }
        monitor.start(queue: DispatchQueue(label: "dev.cmux.mobile.network-cost"))
        #endif
    }

    public var cost: NetworkCost { lock.withLock { current } }

    func set(_ cost: NetworkCost) { lock.withLock { current = cost } }
}
