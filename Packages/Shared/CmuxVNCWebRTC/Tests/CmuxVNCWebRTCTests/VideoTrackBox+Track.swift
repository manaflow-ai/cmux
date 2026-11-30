import CmuxVNCWebRTC
import WebRTC

extension VideoTrackBox {
    /// The libwebrtc track behind the opaque handle (the engine is linked into the tests).
    var track: RTCVideoTrack {
        guard let track = handle as? RTCVideoTrack else { preconditionFailure("a VideoTrackBox holds an RTCVideoTrack") }
        return track
    }
}
