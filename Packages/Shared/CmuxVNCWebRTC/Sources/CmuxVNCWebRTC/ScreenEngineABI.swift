// The one interface between CmuxVNCWebRTC (no libwebrtc) and CmuxScreenEngine (libwebrtc).
// This file is compiled into both modules (Sources/CmuxScreenEngine/ScreenEngineABI.swift is a
// symlink to it): the engine is a separate image the macOS app dlopens on first use, so it can
// share no Swift types with CmuxVNCWebRTC without carrying a second copy of them. The Objective-C
// runtime matches these protocols across images by their Objective-C names, so a cast from either
// side sees the other's conformance. Only Objective-C types cross: strings, data, numbers, blocks
// and opaque objects. Change a requirement and bump the entry class's version (CmuxScreenEngineEntryV1).
import CoreGraphics
import CoreVideo
import Foundation

/// The engine's entry point: one instance per process (the class is found by name).
@objc(CmuxScreenEngineEntry) public protocol ScreenEngineEntry: NSObjectProtocol, Sendable {
    /// A peer connection. `iceServers` is the JSON of `[ICEServerConfig]`; `events` gets every
    /// event (``ScreenEnginePeerEvent``) on libwebrtc's threads.
    func makePeer(iceServers: Data, relayOnly: Bool,
                  events: @escaping @Sendable (Int, String?, String?, Int32, Data?, AnyObject?) -> Void) throws -> any ScreenEnginePeer
    /// A screencast video source for a host's screen track.
    func makeScreenSource() -> any ScreenEngineVideoSource
    /// Receive codec names, in the factory's order (diagnostics).
    func receiveCodecNames() -> [String]
}

/// The `kind` an event carries (the first argument of `makePeer`'s `events`).
public enum ScreenEnginePeerEvent {
    /// A local ICE candidate: (sdp, sdpMid, sdpMLineIndex).
    public static let candidate = 0
    public static let open = 1
    /// A message on the primary channel (data).
    public static let message = 2
    /// A message on the `focus` channel (data).
    public static let focus = 3
    public static let closed = 4
    /// The ICE pair in use: (local type, remote type).
    public static let path = 5
    /// Viewer: the host's screen track (object: the libwebrtc `RTCVideoTrack`).
    public static let video = 6
}

/// The engine's error domain (NSError across the boundary).
public enum ScreenEngineErrorCode {
    public static let domain = "dev.cmux.screen-engine"
    /// `peer(message)`: localizedDescription carries the message.
    public static let peer = 1
    public static let closed = 2
}

/// One libwebrtc peer connection (the engine's VNCPeerLink).
@objc(CmuxScreenEnginePeer) public protocol ScreenEnginePeer: NSObjectProtocol {
    func offer(label: String, receiveVideo: Bool, unorderedLabel: String?, focusLabel: String?) async throws -> String
    /// `encoding` is the JSON of the sender parameters (``ScreenEngineEncoding``); `video` a ``ScreenEngineVideoSource``.
    func answer(offer: String, video: AnyObject?, encoding: Data?) async throws -> String
    func applyVideo(_ encoding: Data)
    func accept(answer: String) async throws
    func addCandidate(sdp: String, sdpMid: String?, sdpMLineIndex: Int32) async
    func send(_ data: Data) async throws
    /// JSON of ``ScreenEngineMetrics``.
    func metrics() async -> Data
    func close()
    func sendTextPaced(_ text: String) async throws
    func sendText(_ text: String, on label: String?) -> Bool
    func sendText(_ text: String, onlyOn label: String) -> Bool
    func hasOpenChannel(_ label: String) -> Bool
    /// JSON of ``ScreenEngineVideoStats``.
    func videoStats() async -> Data
    /// PLI + FIR counts; negative before video is sent.
    func keyframeRequests() async -> Int
    func outboundVideoSummary() async -> String
    func setStallHandler(_ handler: (@Sendable (Bool) -> Void)?)
    func setCandidateErrorHandler(_ handler: (@Sendable (Int, String, String) -> Void)?)
}

/// The host's screen as a libwebrtc video source.
@objc(CmuxScreenEngineVideoSource) public protocol ScreenEngineVideoSource: NSObjectProtocol {
    /// Sends `crop` of `pixelBuffer` (32BGRA or NV12) as the next frame.
    func push(_ pixelBuffer: CVPixelBuffer, crop: CGRect, timestampNs: Int64)
}

/// The screen sender's parameters, as JSON across the boundary.
public struct ScreenEngineEncoding: Codable, Sendable, Equatable {
    /// `maintainResolution`, `maintainFramerate` or `disabled`.
    public var degradation: String
    public var maxBitrate: Int
    public var minBitrate: Int?
    public var maxFramerate: Int
    public var scaleDown: Double
    public init(degradation: String, maxBitrate: Int, minBitrate: Int?, maxFramerate: Int, scaleDown: Double) {
        self.degradation = degradation
        self.maxBitrate = maxBitrate
        self.minBitrate = minBitrate
        self.maxFramerate = maxFramerate
        self.scaleDown = scaleDown
    }
}

/// A snapshot of the transport (VNCPeerLink.Metrics).
public struct ScreenEngineMetrics: Codable, Sendable {
    public var rttMs: Double?
    public var availableOutgoingKbps: Double?
    public var bytesSent: Double = 0
    public var bytesReceived: Double = 0
    public var backlogBytes: UInt64 = 0
    public init(backlogBytes: UInt64 = 0) { self.backlogBytes = backlogBytes }
}

/// Inbound video numbers (ScreenStreamViewer.VideoStats).
public struct ScreenEngineVideoStats: Codable, Sendable {
    public var fps: Double?
    public var rttMs: Double?
    public var jitterBufferMs: Double?
    public var codec: String?
    public var decoder: String?
    public var bytesReceived: Double = 0
    public var framesDecoded: Double = 0
    public var framesReceived: Double = 0
    public var framesDropped: Double = 0
    public var totalDecodeTime: Double = 0
    public var freezeCount: Double = 0
    public var packetsLost: Double = 0
    public var qpSum: Double = 0
    public var transportBytesReceived: Double = 0
    public init() {}
}
