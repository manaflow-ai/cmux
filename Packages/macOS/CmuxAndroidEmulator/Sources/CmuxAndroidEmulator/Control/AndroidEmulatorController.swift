import CoreGraphics
import Foundation
import SwiftProtobuf

/// One decoded emulator frame: tightly packed RGBX8888 rows.
public struct AndroidEmulatorFrame: Sendable {
    public var width: Int
    public var height: Int
    public var pixels: Data
    public var sequence: UInt32
    /// When the emulator produced the frame (Unix µs), for latency measurement.
    public var timestampMicroseconds: UInt64 = 0
    /// True when the pixels came through the shared-memory side channel.
    public var viaSharedMemory = false

    public init(width: Int, height: Int, pixels: Data, sequence: UInt32, timestampMicroseconds: UInt64 = 0, viaSharedMemory: Bool = false) {
        self.width = width
        self.height = height
        self.pixels = pixels
        self.sequence = sequence
        self.timestampMicroseconds = timestampMicroseconds
        self.viaSharedMemory = viaSharedMemory
    }

    public var bytesPerRow: Int { width * 4 }

    /// Bytes in a `width` × `height` RGBX frame, or nil when the geometry is not positive or
    /// the size does not fit in `Int`.
    public static func byteCount(width: Int, height: Int) -> Int? {
        guard width > 0, height > 0 else { return nil }
        let (row, rowOverflow) = width.multipliedReportingOverflow(by: 4)
        let (total, totalOverflow) = row.multipliedReportingOverflow(by: height)
        return rowOverflow || totalOverflow ? nil : total
    }

    public func makeCGImage() -> CGImage? {
        guard let byteCount = Self.byteCount(width: width, height: height), pixels.count >= byteCount,
              let provider = CGDataProvider(data: pixels as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: bytesPerRow,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// The emulator returned no screenshot because its display is off. Callers map this to
/// their own localized recovery message.
public struct AndroidEmulatorDisplayOffError: Error, CustomStringConvertible, Sendable {
    public init() {}
    public var description: String { "The emulator display is off." }
}

/// Logical Android navigation and hardware keys, sent as W3C key names.
public enum AndroidEmulatorKey: String, Sendable, CaseIterable, Codable {
    case back = "GoBack"
    case home = "GoHome"
    case recents = "AppSwitch"
    case power = "Power"
    case volumeUp = "AudioVolumeUp"
    case volumeDown = "AudioVolumeDown"
    case enter = "Enter"
    case backspace = "Backspace"
    case delete = "Delete"
    case tab = "Tab"
    case escape = "Escape"
    case arrowLeft = "ArrowLeft"
    case arrowRight = "ArrowRight"
    case arrowUp = "ArrowUp"
    case arrowDown = "ArrowDown"

    /// Accepts CLI-friendly aliases (`back`, `home`, `recents`, `enter`, …) and raw W3C names.
    public init?(name: String) {
        let lowered = name.lowercased()
        if let match = Self.allCases.first(where: { $0.rawValue.lowercased() == lowered || "\($0)".lowercased() == lowered }) {
            self = match
            return
        }
        switch lowered {
        case "overview", "appswitch", "app-switch": self = .recents
        case "volume-up": self = .volumeUp
        case "volume-down": self = .volumeDown
        case "return": self = .enter
        default: return nil
        }
    }
}

/// Typed access to the emulator's `EmulatorController` gRPC service.
///
/// All coordinates are device pixels in the current display orientation, matching what
/// `uiautomator dump` reports in `bounds`.
public final class AndroidEmulatorController: Sendable {
    public let emulator: RunningEmulator
    private let channel: EmulatorGRPCChannel

    private init(emulator: RunningEmulator, channel: EmulatorGRPCChannel) {
        self.emulator = emulator
        self.channel = channel
    }

    public static func connect(to emulator: RunningEmulator) async throws -> AndroidEmulatorController {
        let channel = try await EmulatorGRPCChannel.connect(port: emulator.grpcPort, token: emulator.grpcToken)
        return AndroidEmulatorController(emulator: emulator, channel: channel)
    }

    public func close() { channel.close() }
    public var isConnected: Bool { channel.isActive }

    // MARK: Status

    public func isBooted() async throws -> Bool {
        let status: Android_Emulation_Control_EmulatorStatus = try await channel.unary(
            "getStatus", Google_Protobuf_Empty()
        )
        return status.booted
    }

    /// Polls until Android reports boot completion.
    public func waitUntilBooted(timeout: Duration = .seconds(300)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while clock.now < deadline {
            try Task.checkCancellation()
            do {
                if try await isBooted() { return }
            } catch let error as EmulatorGRPCError
                where error.code == EmulatorGRPCError.unavailable
                    || error.code == EmulatorGRPCError.deadlineExceeded {
                // The service is still starting; keep polling. Anything else (auth,
                // protocol, a dropped connection) will not fix itself, so it propagates.
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw EmulatorGRPCError(code: 4, message: "\(emulator.avdName) did not finish booting")
    }

    /// Native display size in device pixels.
    public func displaySize() async throws -> CGSize {
        var format = Android_Emulation_Control_ImageFormat()
        format.format = .png
        let image: Android_Emulation_Control_Image = try await channel.unary("getScreenshot", format)
        return CGSize(width: Int(image.format.width), height: Int(image.format.height))
    }

    // MARK: Screen

    public enum FrameTransport: Sendable, Equatable {
        /// Pixels inline in each gRPC message.
        case grpc
        /// Pixels written by the emulator into a shared file mapping; gRPC carries metadata only.
        case sharedMemory
    }

    /// Streams frames scaled to fit `maxPixelSize` (both dimensions required to scale) until
    /// cancelled. With `.sharedMemory`, falls back to `.grpc` if the emulator sends inline
    /// pixels anyway (older emulators ignore the transport).
    public func streamFrames(
        fitting maxPixelSize: CGSize,
        transport: FrameTransport = .sharedMemory,
        onFrame: @Sendable (AndroidEmulatorFrame) async throws -> Void
    ) async throws {
        var format = Android_Emulation_Control_ImageFormat()
        format.format = .rgba8888
        format.width = UInt32(max(0, maxPixelSize.width.rounded()))
        format.height = UInt32(max(0, maxPixelSize.height.rounded()))

        var buffer: SharedFrameBuffer?
        if transport == .sharedMemory, format.width > 0, format.height > 0 {
            // Sized for the requested box; the emulator fits the display inside it.
            buffer = try SharedFrameBuffer(width: Int(format.width), height: Int(format.height))
            var side = Android_Emulation_Control_ImageTransport()
            side.channel = .mmap
            side.handle = buffer!.handle
            format.transport = side
        }
        let sharedBuffer = buffer
        try await channel.serverStreaming("streamScreenshot", format) { (image: Android_Emulation_Control_Image) in
            let width = Int(image.format.width)
            let height = Int(image.format.height)
            // Drop frames whose geometry is invalid or does not fit the pixels they carry.
            guard let byteCount = AndroidEmulatorFrame.byteCount(width: width, height: height) else { return }
            let pixels: Data
            let shared: Bool
            if !image.image.isEmpty {
                guard image.image.count >= byteCount else { return }
                pixels = image.image
                shared = false
            } else if let sharedBuffer {
                guard byteCount <= sharedBuffer.byteCount else { return }
                pixels = sharedBuffer.snapshot(byteCount: byteCount)
                shared = true
            } else {
                return
            }
            try await onFrame(AndroidEmulatorFrame(
                width: width, height: height, pixels: pixels, sequence: image.seq,
                timestampMicroseconds: image.timestampUs, viaSharedMemory: shared
            ))
        }
        withExtendedLifetime(sharedBuffer) {}
    }

    /// Waits until two consecutive low-resolution frames are identical, so captures and UI
    /// dumps never land mid-transition. Returns false if the screen kept changing until
    /// `timeout` (an animation or video), in which case callers proceed with what is there.
    @discardableResult
    public func waitForStableScreen(
        timeout: Duration = .seconds(3),
        interval: Duration = .milliseconds(120)
    ) async throws -> Bool {
        var format = Android_Emulation_Control_ImageFormat()
        format.format = .rgba8888
        format.width = 135
        format.height = 300
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var previous: Data?
        while clock.now < deadline {
            let image: Android_Emulation_Control_Image = try await channel.unary("getScreenshot", format)
            if let previous, previous == image.image { return true }
            previous = image.image
            try await Task.sleep(for: interval)
        }
        return false
    }

    /// A full-resolution PNG screenshot.
    public func screenshotPNG() async throws -> Data {
        var format = Android_Emulation_Control_ImageFormat()
        format.format = .png
        let image: Android_Emulation_Control_Image = try await channel.unary("getScreenshot", format)
        // The emulator answers with an empty image while its display is off.
        guard !image.image.isEmpty else { throw AndroidEmulatorDisplayOffError() }
        return image.image
    }

    // MARK: Input

    /// Sends one touch sample. `pressed == false` lifts the finger.
    public func touch(x: Int, y: Int, pressed: Bool, identifier: Int32 = 0) async throws {
        var touch = Android_Emulation_Control_Touch()
        // Clamp instead of trapping on out-of-range input from agents.
        touch.x = Int32(clamping: x)
        touch.y = Int32(clamping: y)
        touch.identifier = identifier
        touch.pressure = pressed ? 1024 : 0
        var event = Android_Emulation_Control_TouchEvent()
        event.touches = [touch]
        let _: Google_Protobuf_Empty = try await channel.unary("sendTouch", event)
    }

    /// Runs `body`, which starts with the press, and always lifts the finger at `release`
    /// when it fails or is cancelled, including when the press itself fails: the emulator
    /// may have applied a press whose reply was lost. The lift runs in an unstructured task
    /// so a cancelled caller cannot cancel it.
    private func withPressedTouch(
        releaseAt release: @escaping @Sendable () -> (x: Int, y: Int),
        _ body: () async throws -> Void
    ) async throws {
        do {
            try await body()
        } catch {
            let point = release()
            await Task { try? await self.touch(x: point.x, y: point.y, pressed: false) }.value
            throw error
        }
    }

    public func tap(x: Int, y: Int) async throws {
        try await withPressedTouch(releaseAt: { (x, y) }) {
            try await touch(x: x, y: y, pressed: true)
            try await Task.sleep(for: .milliseconds(40))
            try await touch(x: x, y: y, pressed: false)
        }
    }

    public func longPress(x: Int, y: Int, duration: Duration = .milliseconds(800)) async throws {
        try await withPressedTouch(releaseAt: { (x, y) }) {
            try await touch(x: x, y: y, pressed: true)
            try await Task.sleep(for: duration)
            try await touch(x: x, y: y, pressed: false)
        }
    }

    public func swipe(from start: CGPoint, to end: CGPoint, durationMilliseconds: Int = 300) async throws {
        let total = max(16, durationMilliseconds)
        let steps = max(8, total / 16)
        let endX = Int(end.x.rounded()), endY = Int(end.y.rounded())
        let pause = Duration.milliseconds(total / steps)
        // From the press on, any failure or cancellation still lifts the finger.
        try await withPressedTouch(releaseAt: { (endX, endY) }) {
            try await touch(x: Int(start.x.rounded()), y: Int(start.y.rounded()), pressed: true)
            try await Task.sleep(for: pause)
            for step in 1...steps {
                let fraction = Double(step) / Double(steps)
                let x = start.x + (end.x - start.x) * fraction
                let y = start.y + (end.y - start.y) * fraction
                try await touch(x: Int(x.rounded()), y: Int(y.rounded()), pressed: true)
                try await Task.sleep(for: pause)
            }
            try await touch(x: endX, y: endY, pressed: false)
        }
    }

    /// Types literal text into the focused field.
    public func type(_ text: String) async throws {
        var event = Android_Emulation_Control_KeyboardEvent()
        event.eventType = .keypress
        event.text = text
        let _: Google_Protobuf_Empty = try await channel.unary("sendKey", event)
    }

    public func press(_ key: AndroidEmulatorKey) async throws {
        var event = Android_Emulation_Control_KeyboardEvent()
        event.eventType = .keypress
        event.key = key.rawValue
        let _: Google_Protobuf_Empty = try await channel.unary("sendKey", event)
    }
}
