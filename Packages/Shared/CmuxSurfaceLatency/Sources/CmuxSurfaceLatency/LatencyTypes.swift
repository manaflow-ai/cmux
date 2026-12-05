import Foundation

/// The feature surfaces this package times (the `surface` codes of
/// `cmux-next-ios/contract/telemetry/latency_window.json` that belong to the feature lane;
/// `link_rtt`, `dial` and `ttu` are the link lane's). `rawValue` is the catalog code.
public enum LatencySurface: String, Sendable, CaseIterable {
    /// One request to the Mac (daemon or acpmux), by method (`op`).
    case rpc
    /// A key typed to the first output that follows it.
    case terminalEcho = "terminal_echo"
    /// A key typed to the frame that shows its echo.
    case terminalVisible = "terminal_visible"
    /// One output batch handed to the terminal engine to parsed.
    case terminalRender = "terminal_render"
    /// A stream asked for to its first decoded frame (`op` is the stream kind).
    case streamStart = "stream_start"
    /// Host capture to decoded on the phone, where the host stamps frames (`op` is the stream kind).
    case streamFrameAge = "stream_frame_age"
    /// Per stream: fps, freezes, decode drops and bitrate over a visible window (`op` is the stream kind).
    case streamQuality = "stream_quality"
    /// A real transfer to the Mac: duration and bytes.
    case upload
    /// A real transfer from the Mac: duration and bytes.
    case download
    /// A push's delivery to the app opening it.
    case pushOpen = "push_open"
}

/// How a timed operation ended.
public enum LatencyOutcome: String, Sendable, CaseIterable {
    case ok
    case fail
    case timeout
}

/// What a stream shows (`stream_kind` in the catalog).
public enum StreamKind: String, Sendable, CaseIterable {
    case browser
    case gui
    case simulator
}

/// How the phone reached the Mac when a sample was taken: the link's current state, as codes of
/// the catalog (`transport`, `path`, `network`). A code the catalog does not list is `unknown`
/// (or absent for `network`), never free text.
public struct LatencyContext: Sendable, Equatable {
    public var transport: String?
    public var path: String?
    public var network: String?
    /// False for a sample that straddled the app leaving the foreground (only kept where it is
    /// still meaningful, such as `push_open`).
    public var appForeground: Bool

    public init(transport: String? = nil, path: String? = nil, network: String? = nil, appForeground: Bool = true) {
        self.transport = transport
        self.path = path
        self.network = network
        self.appForeground = appForeground
    }

    /// No link known yet.
    public static let unknown = LatencyContext()
}

/// Counters a surface adds to its window beside the histogram: bytes moved, stream quality, the
/// terminal's input and output counts. Every field is optional; a sink adds counts and keeps the
/// newest of the p50 fields and the largest of the maxima.
public struct SurfaceSummary: Sendable, Equatable {
    public var surface: LatencySurface
    public var op: String
    public var context: LatencyContext
    public var bytes: Double?
    /// Operations that timed out with no duration to record (a key that never got output).
    public var timeoutCount: Double?
    public var freezeCount: Double?
    public var freezeMs: Double?
    public var droppedFrames: Double?
    public var decodedFpsP50: Double?
    public var bitrateKbpsP50: Double?
    public var inputCount: Double?
    public var outputCount: Double?
    public var droppedBytes: Double?
    public var maxQueueBytes: Double?

    public init(surface: LatencySurface, op: String, context: LatencyContext = .unknown, bytes: Double? = nil,
                timeoutCount: Double? = nil,
                freezeCount: Double? = nil, freezeMs: Double? = nil, droppedFrames: Double? = nil,
                decodedFpsP50: Double? = nil, bitrateKbpsP50: Double? = nil, inputCount: Double? = nil,
                outputCount: Double? = nil, droppedBytes: Double? = nil, maxQueueBytes: Double? = nil) {
        self.surface = surface
        self.op = op
        self.context = context
        self.bytes = bytes
        self.timeoutCount = timeoutCount
        self.freezeCount = freezeCount
        self.freezeMs = freezeMs
        self.droppedFrames = droppedFrames
        self.decodedFpsP50 = decodedFpsP50
        self.bitrateKbpsP50 = bitrateKbpsP50
        self.inputCount = inputCount
        self.outputCount = outputCount
        self.droppedBytes = droppedBytes
        self.maxQueueBytes = maxQueueBytes
    }
}

/// Where a timed sample goes. `record(surface:op:ms:outcome:context:)` is the signature of the
/// shared recorder's entry point (`LatencyRecorder.shared`, the link lane's PR); the app adapts
/// that recorder to this protocol, so nothing in the kit imports it. A sink is called from any
/// thread and returns at once: it only records into memory.
public protocol LatencySink: Sendable {
    func record(surface: LatencySurface, op: String, ms: Double, outcome: LatencyOutcome, context: LatencyContext)
    /// Counters beside the histogram (see ``SurfaceSummary``). Optional: a sink without them ignores them.
    func recordSummary(_ summary: SurfaceSummary)
}

public extension LatencySink {
    func recordSummary(_ summary: SurfaceSummary) {}
}
