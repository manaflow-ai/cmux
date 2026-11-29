import Foundation
import WebRTC

/// The engine's entry point. CmuxVNCWebRTC's `ScreenEngine` finds this class by its Objective-C
/// name: already in the process when the engine is linked in (iOS, cmux Remote, cmux-vnc-host,
/// tests), or after it dlopens CmuxScreenEngine.framework (the macOS app, which keeps libwebrtc
/// out of its launch: CMUX-631).
@objc(CmuxScreenEngineEntryV1)
public final class ScreenEngineEntryV1: NSObject, ScreenEngineEntry {
    override public init() { super.init() }

    public func makePeer(iceServers: Data, relayOnly: Bool,
                         events: @escaping @Sendable (Int, String?, String?, Int32, Data?, AnyObject?) -> Void) throws -> any ScreenEnginePeer {
        let servers = try JSONDecoder().decode([EngineICEServer].self, from: iceServers)
        return try VNCPeerLink(iceServers: servers, relayOnly: relayOnly, events: events)
    }

    public func makeScreenSource() -> any ScreenEngineVideoSource { ScreenVideoSource() }

    public func receiveCodecNames() -> [String] { VNCPeerLink.receiveCodecNames() }
}

/// CmuxVNCWebRTC's ICEServerConfig, as its JSON.
struct EngineICEServer: Decodable {
    var urls: [String]
    var username: String?
    var credential: String?
}

/// The engine's errors, as CmuxVNCWebRTC's adapter reads them back (ScreenEngineErrorCode).
enum EngineError {
    static func peer(_ message: String) -> NSError {
        NSError(domain: ScreenEngineErrorCode.domain, code: ScreenEngineErrorCode.peer,
                userInfo: [NSLocalizedDescriptionKey: message])
    }
    static var closed: NSError { NSError(domain: ScreenEngineErrorCode.domain, code: ScreenEngineErrorCode.closed) }
}
