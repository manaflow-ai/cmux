public import IOSurface

/// One capture device AVFoundation lists while screen capture devices are allowed (a wired iPhone's
/// is model `iOS Device`, named like the phone).
public struct IPhoneCaptureDevice: Sendable, Equatable, Encodable {
    public let uniqueID: String
    public let modelID: String
    public let name: String

    public init(uniqueID: String, modelID: String, name: String) {
        self.uniqueID = uniqueID
        self.modelID = modelID
        self.name = name
    }

    enum CodingKeys: String, CodingKey {
        case uniqueID = "unique_id"
        case modelID = "model_id"
        case name
    }
}

/// macOS's Camera grant for cmux, which every capture device needs (an iPhone's screen too).
public enum IPhoneCameraAccess: String, Sendable {
    case granted
    case notDetermined = "not_determined"
    case denied
    case restricted
}

/// Where a wired iPhone's live screen comes from: AVFoundation in the app (``AVIPhoneCaptureSource``),
/// a fake in tests. One source serves one stream. ``IPhoneScreenStream`` decides what to call when
/// (cmux-phone-core `live_screen`); a source only does it and reports back.
@MainActor
public protocol IPhoneCaptureSource: AnyObject {
    var cameraAccess: IPhoneCameraAccess { get }
    /// Asks macOS for the Camera (its alert, the first time); true when allowed.
    func askCamera() async -> Bool
    /// Allows screen capture devices in this process and calls `changed` with the capture devices now and each time
    /// one connects or disconnects, until ``stop()``.
    func watchDevices(_ changed: @escaping @MainActor ([IPhoneCaptureDevice]) -> Void)
    /// Streams the device `uniqueID`: `frame` gets each frame's surface (at most one waits at a time), `failed` once
    /// with a word for why it could not start or stopped.
    func start(uniqueID: String, frame: @escaping @MainActor (IOSurface) -> Void,
               failed: @escaping @MainActor (String) -> Void)
    /// Ends the session and the device watch; no callback runs after it.
    func stop()
}
