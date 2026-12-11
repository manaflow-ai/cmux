// SPDX-License-Identifier: GPL-3.0-or-later
import AVFoundation
import CoreImage
import CoreMediaIO
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A wired iPhone's screen as the capture device QuickTime's New Movie Recording uses: CoreMediaIO's screen capture
/// devices (`kCMIOHardwarePropertyAllowScreenCaptureDevices`) make each wired, trusted phone an external muxed
/// `AVCaptureDevice` named like the phone (its lockdown `DeviceName`). The latest frame is kept for screenshots.
///
/// Runs in the Computer Use worker so the Camera grant is cmux Remote's, asked once in the existing setup. On macOS 27 with iOS 27.2 the
/// stream setup was seen to fail inside Apple's capture assistant ("valeria connection not seen"); callers fall back
/// to `devicectl`'s screenshot then.
final class IPhoneScreenCapture: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable { // crash-allow: `state` is behind `lock`; AVCaptureSession is started and stopped on `queue`
    enum Failure: Error, Equatable {
        case noCaptureDevice(String)
        case noFrame
    }

    private let queue = DispatchQueue(label: "cmux.iphone.capture", qos: .userInitiated)
    private struct State {
        var sessions: [String: AVCaptureSession] = [:]
        var latest: [String: CGImage] = [:]
    }

    private let lock = NSLock()
    private var stateStorage = State()
    private func withState<T>(_ body: (inout State) -> T) -> T { lock.withLock { body(&stateStorage) } }
    private let context = CIContext()

    /// Allows screen capture devices in this process (once; idempotent).
    static func allowScreenCaptureDevices() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)
    }

    /// The capture device of the phone named `deviceName`; the phones' devices appear a moment after allowing.
    static func device(named deviceName: String, wait: TimeInterval = 2) async -> AVCaptureDevice? {
        allowScreenCaptureDevices()
        let deadline = Date().addingTimeInterval(wait)
        // wakeup-allow: a bounded wait (2 s) while a screenshot is in flight: the capture devices appear a moment after
        // allowing them, and AVCaptureDevice has no notification for a muxed screen device here; the wait ends either way.
        repeat {
            let devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified).devices
            if let match = devices.first(where: { $0.modelID == "iOS Device" && $0.localizedName == deviceName }) { return match }
            // wakeup-allow: see above; ends at the deadline.
            try? await Task.sleep(for: .milliseconds(100))
        } while Date() < deadline
        return nil
    }

    /// Starts streaming the phone `udid` (its capture device named `deviceName`); frames arrive as the screen changes.
    func start(udid: String, deviceName: String) async throws {
        if withState({ $0.sessions[udid] != nil }) { return }
        guard let device = await Self.device(named: deviceName) else { throw Failure.noCaptureDevice(deviceName) }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.setSampleBufferDelegate(self, queue: queue)
        session.beginConfiguration()
        if session.canAddInput(input) { session.addInput(input) }
        if session.canAddOutput(output) { session.addOutput(output) }
        session.commitConfiguration()
        output.connections.first.map { $0.isEnabled = true }
        withState { $0.sessions[udid] = session }
        queue.async { session.startRunning() }
    }

    func stop(udid: String) {
        let session = withState { $0.sessions.removeValue(forKey: udid) }
        queue.async { session?.stopRunning() }
    }

    /// Writes the latest frame of `udid` as PNG; waits up to `wait` for a first frame.
    func screenshot(udid: String, to file: URL, wait: TimeInterval = 4) async throws {
        let deadline = Date().addingTimeInterval(wait)
        // wakeup-allow: a bounded wait (4 s) for the stream's first frame while a screenshot is in flight; it ends at
        // the deadline.
        while true {
            if let image = withState({ $0.latest[udid] }) {
                guard let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil)
                else { throw Failure.noFrame }
                CGImageDestinationAddImage(destination, image, nil)
                guard CGImageDestinationFinalize(destination) else { throw Failure.noFrame }
                return
            }
            if Date() >= deadline { throw Failure.noFrame }
            // wakeup-allow: see above; ends at the deadline.
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let frame = CIImage(cvPixelBuffer: pixels)
        guard let image = context.createCGImage(frame, from: frame.extent) else { return }
        withState { state in
            guard let udid = state.sessions.first(where: { $0.value.outputs.contains(output) })?.key else { return }
            state.latest[udid] = image
        }
    }
}
