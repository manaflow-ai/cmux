import CmuxNextCompat
import CoreMedia
import CoreVideo
import Foundation
import Network

/// A wired iPhone's live screen in the phone pane: the Computer Use worker's frame socket (``IPhoneLiveCapture/watch``)
/// read off the main thread, each BGRA frame copied into an IOSurface-backed pixel buffer from a pool and handed to
/// the main actor as a sample shown at once (``PhoneScreenView/show(sample:)``), about 40 a second with no image
/// encoding. While main is busy only the newest frame waits, so the pane never falls behind the phone.
///
/// The open connection is what keeps the phone's capture session running: ``stop()`` closes it (the pane hid, closed
/// or shows another phone), and the worker stops the session once nothing else uses it. When the worker ends the
/// stream (the phone was unplugged) or it fails, ``onEnd`` runs once; never after ``stop()``.
@MainActor
final class IPhoneLiveStream {
    /// Called on the main thread with each frame, ready to enqueue.
    var onSample: (@MainActor (CMSampleBuffer) -> Void)?
    /// Called once when the worker ended the stream or it failed.
    var onEnd: (@MainActor () -> Void)?

    private let connection: NWConnection
    private let secret: String
    private let reader: IPhoneLiveFrameReader
    private var stopped = false

    init(port: UInt16, secret: String) {
        connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any, using: .tcp)
        self.secret = secret
        reader = IPhoneLiveFrameReader()
    }

    func start() {
        reader.deliver = { [weak self] in self?.deliverNewest() }
        reader.ended = { [weak self] in self?.ended() }
        reader.start(connection, hello: Data((secret + "\n").utf8))
    }

    /// Closes the connection; no frame or end is reported after it.
    func stop() {
        stopped = true
        onSample = nil
        onEnd = nil
        connection.cancel()
    }

    private func deliverNewest() {
        guard !stopped, let sample = reader.takeNewest() else { return }
        onSample?(sample.buffer)
    }

    private func ended() {
        guard !stopped else { return }
        stopped = true
        onSample = nil
        onEnd?()
        onEnd = nil
    }
}

/// The socket side of ``IPhoneLiveStream``: reads run on ``queue`` (Network calls back on it, one at a time); the
/// newest sample and the main-actor hops are behind a lock.
final class IPhoneLiveFrameReader: Sendable {
    /// A sample handed from the reader's queue to the main actor.
    // crash-allow: CMSampleBuffer is immutable once made and Core Media retains it across threads.
    struct Sample: @unchecked Sendable {
        let buffer: CMSampleBuffer
    }

    private struct State {
        var newest: Sample?
        /// A main-actor hop is on its way: a new frame only replaces ``newest``.
        var hopping = false
        var ended = false
        var pool: CVPixelBufferPool?
        var poolSize = (0, 0)
        var format: CMVideoFormatDescription?
        var deliver: (@MainActor @Sendable () -> Void)?
        var end: (@MainActor @Sendable () -> Void)?
    }

    let queue = DispatchQueue(label: "com.cmuxterm.next.iphone-live", qos: .userInteractive)
    private let state = Mutex(State())

    var deliver: (@MainActor @Sendable () -> Void)? {
        get { state.withLock { $0.deliver } }
        set { state.withLock { $0.deliver = newValue } }
    }

    var ended: (@MainActor @Sendable () -> Void)? {
        get { state.withLock { $0.end } }
        set { state.withLock { $0.end = newValue } }
    }

    /// Opens `connection` on ``queue``, says `hello` (the secret line) and reads frames until it ends. Nonisolated, so
    /// Network's handlers are never taken for the main actor's.
    func start(_ connection: NWConnection, hello: Data) {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                connection.send(content: hello, completion: .contentProcessed { _ in })
                readHeader(connection)
            case .failed, .cancelled:
                end()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func readHeader(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: IPhoneLiveFrameHeader.size, maximumLength: IPhoneLiveFrameHeader.size) {
            [self] data, _, _, error in
            guard error == nil, let data, let header = IPhoneLiveFrameHeader(data) else { return end(connection) }
            connection.receive(minimumIncompleteLength: header.payloadLength, maximumLength: header.payloadLength) {
                [self] payload, _, complete, error in
                guard error == nil, let payload, payload.count == header.payloadLength else { return end(connection) }
                if let sample = sample(header, payload) { offer(sample) }
                if complete { return end(connection) }
                readHeader(connection)
            }
        }
    }

    /// The newest frame, once; nil when it was taken already.
    func takeNewest() -> Sample? {
        state.withLock { state in
            state.hopping = false
            defer { state.newest = nil }
            return state.newest
        }
    }

    private func offer(_ sample: Sample) {
        let hop = state.withLock { state -> (@MainActor @Sendable () -> Void)? in
            state.newest = sample
            guard !state.hopping, !state.ended else { return nil }
            state.hopping = true
            return state.deliver
        }
        guard let hop else { return }
        // task-owner: one main-actor hop at a time (``State/hopping``); it ends when the newest frame is enqueued.
        Task { @MainActor in hop() }
    }

    private func end(_ connection: NWConnection) {
        connection.cancel()
        end()
    }

    func end() {
        let end = state.withLock { state -> (@MainActor @Sendable () -> Void)? in
            guard !state.ended else { return nil }
            state.ended = true
            return state.end
        }
        guard let end else { return }
        // task-owner: reports the stream's end once; it ends at once.
        Task { @MainActor in end() }
    }

    /// The frame as a sample shown at once: its rows copied into a pooled IOSurface-backed buffer.
    private func sample(_ header: IPhoneLiveFrameHeader, _ payload: Data) -> Sample? {
        state.withLock { state -> Sample? in
            if state.pool == nil || state.poolSize != (header.width, header.height) {
                state.pool = Self.pool(width: header.width, height: header.height)
                state.poolSize = (header.width, header.height)
                state.format = nil
            }
            guard let pool = state.pool else { return nil }
            var made: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let pixels = made else { return nil }
            Self.copy(payload, rowBytes: header.bytesPerRow, rows: header.height, into: pixels)
            if state.format.map({ !CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pixels) }) ?? true {
                var format: CMVideoFormatDescription?
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
                state.format = format
            }
            guard let format = state.format else { return nil }
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                            decodeTimeStamp: .invalid)
            var buffer: CMSampleBuffer?
            guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixels, formatDescription: format,
                                                           sampleTiming: &timing, sampleBufferOut: &buffer) == noErr,
                  let buffer else { return nil }
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: true),
               CFArrayGetCount(attachments) > 0 {
                let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
                CFDictionarySetValue(first, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
            return Sample(buffer: buffer)
        }
    }

    private static func pool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        return pool
    }

    private static func copy(_ payload: Data, rowBytes: Int, rows: Int, into pixels: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pixels, [])
        defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixels) else { return }
        let stride = CVPixelBufferGetBytesPerRow(pixels)
        let width = min(rowBytes, stride, CVPixelBufferGetWidth(pixels) * 4)
        payload.withUnsafeBytes { source in
            guard let from = source.baseAddress else { return }
            for row in 0..<min(rows, CVPixelBufferGetHeight(pixels)) {
                (base + row * stride).copyMemory(from: from + row * rowBytes, byteCount: width)
            }
        }
    }
}
