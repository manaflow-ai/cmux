import AVFoundation
import CmuxNextCompat
import CoreMediaIO
public import IOSurface
import os

private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "phone.live-screen")

/// A wired iPhone's screen through AVFoundation, as QuickTime Player's New Movie Recording reads it: once a process
/// allows CoreMediaIO's screen capture devices, macOS lists each wired, trusted iPhone as an external muxed capture
/// device (model `iOS Device`). It runs in the app, beside the view it feeds (as the simulator's and Android's
/// streams do): frames go straight to ``PhoneScreenView`` as surfaces, no copy and no process hop. The Camera grant it
/// needs is cmux's own, the one a web page's camera already asks for (`NSCameraUsageDescription`,
/// `com.apple.security.device.camera`).
///
/// The device list is followed with CoreMediaIO's own listener on the system object's device list, where the screen
/// capture devices are published (AVFoundation posts no connect notification for them); the same listener ends a
/// stream whose device left the list (unplugged).
@MainActor
public final class AVIPhoneCaptureSource: IPhoneCaptureSource {
    private var session: AVCaptureSession?
    private var streaming: String?
    private var frames: FrameRelay?
    private var failed: (@MainActor (String) -> Void)?
    private var listener: CMIOObjectPropertyListenerBlock?
    private let queue = DispatchQueue(label: "com.cmuxterm.next.iphone-screen", qos: .userInitiated)

    public init() {}

    public var cameraAccess: IPhoneCameraAccess {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        case .restricted: .restricted
        default: .denied
        }
    }

    public func askCamera() async -> Bool {
        await AVCaptureDevice.requestAccess(for: .video)
    }

    public func watchDevices(_ changed: @escaping @MainActor ([IPhoneCaptureDevice]) -> Void) {
        // Process-wide and left on: turning it off would end another tab's stream of a phone.
        var allow: UInt32 = 1
        var allowAddress = Self.address(kCMIOHardwarePropertyAllowScreenCaptureDevices)
        let status = CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &allowAddress, 0, nil,
                                               UInt32(MemoryLayout<UInt32>.size), &allow)
        if status != 0 { logger.error("allowing screen capture devices failed: \(status, privacy: .public)") }
        if listener == nil {
            let block: CMIOObjectPropertyListenerBlock = { [weak self] _, _ in
                // task-owner: one main-actor hop per device list change; it ends when the list is read.
                Task { @MainActor [weak self] in self?.devicesChanged(changed) }
            }
            var devicesAddress = Self.address(kCMIOHardwarePropertyDevices)
            if CMIOObjectAddPropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &devicesAddress, DispatchQueue.main, block) == 0 {
                listener = block
            }
        }
        changed(Self.devices())
    }

    public func start(uniqueID: String, frame: @escaping @MainActor (IOSurface) -> Void,
                      failed: @escaping @MainActor (String) -> Void) {
        guard session == nil else { return }
        guard let device = AVCaptureDevice(uniqueID: uniqueID) else { return failed("no_capture_device") }
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            logger.info("capture input refused: \(String(describing: error), privacy: .public)")
            return failed("input_refused")
        }
        let session = AVCaptureSession()
        let output = AVCaptureVideoDataOutput()
        // IOSurface-backed BGRA: the view shows each buffer's surface as it is.
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()]
        output.alwaysDiscardsLateVideoFrames = true
        let relay = FrameRelay(frame)
        output.setSampleBufferDelegate(relay, queue: queue)
        session.beginConfiguration()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            session.commitConfiguration()
            return failed("input_refused")
        }
        session.addInput(input)
        session.addOutput(output)
        session.commitConfiguration()
        self.session = session
        streaming = uniqueID
        frames = relay
        self.failed = failed
        // startRunning blocks until the session runs (or fails): off main, in order with a later stop.
        queue.async { session.startRunning() }
    }

    public func stop() {
        if let listener {
            var devicesAddress = Self.address(kCMIOHardwarePropertyDevices)
            CMIOObjectRemovePropertyListenerBlock(CMIOObjectID(kCMIOObjectSystemObject), &devicesAddress, DispatchQueue.main, listener)
        }
        listener = nil
        frames?.end()
        frames = nil
        failed = nil
        streaming = nil
        if let session { queue.async { session.stopRunning() } }
        session = nil
    }

    private func devicesChanged(_ changed: @MainActor ([IPhoneCaptureDevice]) -> Void) {
        guard listener != nil else { return }
        let devices = Self.devices()
        if let streaming, !devices.contains(where: { $0.uniqueID == streaming }), let failed {
            self.failed = nil
            failed("disconnected")
        }
        changed(devices)
    }

    /// The external muxed capture devices listed now.
    private static func devices() -> [IPhoneCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified).devices
            .map { IPhoneCaptureDevice(uniqueID: $0.uniqueID, modelID: $0.modelID, name: $0.localizedName) }
    }

    private static func address(_ selector: Int) -> CMIOObjectPropertyAddress {
        CMIOObjectPropertyAddress(mSelector: CMIOObjectPropertySelector(selector),
                                  mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
                                  mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
    }
}

/// The capture queue's frames to the main actor: at most one hop waits; a newer frame replaces the waiting one, so a
/// busy main thread drops frames instead of queueing them.
private final class FrameRelay: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, Sendable {
    private struct State: @unchecked Sendable { // crash-allow: the pixel buffer is only read on main after the hand-off
        var waiting: CVPixelBuffer?
        var ended = false
    }

    private let state = Mutex(State())
    private let deliver: @MainActor (IOSurface) -> Void

    init(_ deliver: @escaping @MainActor (IOSurface) -> Void) {
        self.deliver = deliver
    }

    func end() { state.withLock { $0.ended = true; $0.waiting = nil } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let hop = state.withLock { state -> Bool in
            guard !state.ended else { return false }
            defer { state.waiting = pixels }
            return state.waiting == nil
        }
        guard hop else { return }
        // task-owner: one main-actor hop at a time; it ends when the newest waiting frame is shown.
        Task { @MainActor [self] in
            let taken = state.withLock { state -> State in
                defer { state.waiting = nil }
                return state
            }
            guard !taken.ended, let pixels = taken.waiting, let surface = CVPixelBufferGetIOSurface(pixels)?.takeUnretainedValue()
            else { return }
            deliver(surface)
        }
    }
}
