#if canImport(UIKit)
import AVFoundation
import CoreMedia
import UIKit
import WebRTC

/// The streamed screen on iOS. `onSize` reports the video's pixel size.
///
/// Two renderers, chosen once per view by ``usesSampleBufferLayer``:
/// - libwebrtc's `RTCMTLVideoView` (the default): hardware-decoded frames go to the GPU, drawn by its
///   `MTKView` on the main thread's display link.
/// - An `AVSampleBufferDisplayLayer` fed from the decode thread (the macOS path, ``SampleBufferSink``),
///   behind a flag until it is tested on a real iPhone. The fleet iphone-sim eval at c443ab92 measured
///   42 ms decode to present (p50) through the Metal view: it drew 230 times while the display ticked
///   449 times, so a decoded frame waited on the main thread's draw loop. The layer shows a frame on
///   the next refresh with no main-thread work.
public final class ScreenVideoView: UIView, @preconcurrency RTCVideoViewDelegate {
    public var onSize: ((CGSize) -> Void)?
    /// Called on the main queue with each rendered frame's arrival time (perf).
    public var onFrame: (() -> Void)?
    /// Whether new views render through the sample buffer layer: `CMUX_MOBILE_SS_RENDERER=layer`
    /// (or `metal`) in the environment, else the `cmux.screenShare.sampleBufferLayer` default (off).
    public static var usesSampleBufferLayer: Bool {
        switch ProcessInfo.processInfo.environment["CMUX_MOBILE_SS_RENDERER"] {
        case "layer": true
        case "metal": false
        default: UserDefaults.standard.bool(forKey: "cmux.screenShare.sampleBufferLayer")
        }
    }

    private let metal: RTCMTLVideoView?
    private let display: AVSampleBufferDisplayLayer?
    /// What the track feeds: ``MetalStamper`` in front of `metal`, or ``SampleBufferSink`` into `display`.
    private let renderer: any RTCVideoRenderer & Sendable
    private let tap = FrameTap()
    private var track: VideoTrackBox?

    public override init(frame: CGRect) {
        if Self.usesSampleBufferLayer {
            let display = AVSampleBufferDisplayLayer()
            let sink = SampleBufferSink(renderer: display.sampleBufferRenderer)
            self.metal = nil
            self.display = display
            renderer = sink
            super.init(frame: frame)
            display.videoGravity = .resize
            display.backgroundColor = UIColor.black.cgColor
            layer.addSublayer(display)
            sink.onSize = { [weak self] size in DispatchQueue.main.async { self?.onSize?(size) } }
        } else {
            let metal = RTCMTLVideoView(frame: .zero)
            self.metal = metal
            self.display = nil
            renderer = MetalStamper(metal: metal)
            super.init(frame: frame)
            metal.videoContentMode = .scaleToFill
            metal.delegate = self
            metal.frame = bounds
            metal.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            addSubview(metal)
        }
        // One main hop pending at most (cmux#66083): while main is busy, frames add to a
        // count instead of queueing a block each; the hop reports every frame it carries.
        let ticks = tap.ticks
        tap.onFrame = { [weak self] in
            guard ticks.tick() else { return }
            DispatchQueue.main.async { for _ in 0 ..< ticks.take() { self?.onFrame?() } }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func layoutSubviews() {
        super.layoutSubviews()
        guard let display else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.frame = bounds
        CATransaction.commit()
    }

    public func attach(_ box: VideoTrackBox) {
        track?.track.remove(renderer)
        track?.track.remove(tap)
        track = box
        box.track.add(renderer)
        box.track.add(tap)
    }

    public func videoView(_ videoView: any RTCVideoRenderer, didChangeVideoSize size: CGSize) {
        onSize?(size)
    }

    deinit {
        track?.track.remove(renderer)
        track?.track.remove(tap)
    }
}

/// The stamp `RTCMTLVideoView` compares to skip a frame it already drew. libwebrtc stamps a
/// received frame with its render time, and with playout delay 0 (``WebRTCFieldTrials``) the render
/// time is 0 for every frame (`VCMTiming::RenderTime` returns zero under low-latency rendering), so
/// every frame matched the view's initial `lastFrameTimeNs` of 0 and none was ever drawn. A frame
/// stamped 0 gets its RTP timestamp plus one instead: distinct for each frame, never 0.
func metalDrawStamp(_ frame: RTCVideoFrame) -> Int64 {
    frame.timeStampNs != 0 ? frame.timeStampNs : Int64(UInt32(bitPattern: frame.timeStamp)) + 1
}

/// Hands each frame to the Metal view with ``metalDrawStamp(_:)`` as its `timeStampNs` (the same
/// buffer, no copy), so the view draws each new frame once.
// crash-allow: `metal` is set once in init and RTCMTLVideoView's renderFrame/setSize are safe off the main thread.
private final class MetalStamper: NSObject, RTCVideoRenderer, @unchecked Sendable {
    /// Held as the renderer protocol (nonisolated, as the track calls it), not as the UIView, so
    /// these calls stay on the decode thread instead of being treated as main-actor sends.
    private let metal: any RTCVideoRenderer
    init(metal: any RTCVideoRenderer) { self.metal = metal }
    func setSize(_ size: CGSize) { metal.setSize(size) }
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let stamp = metalDrawStamp(frame)
        guard stamp != frame.timeStampNs else { metal.renderFrame(frame); return }
        let stamped = RTCVideoFrame(buffer: frame.buffer, rotation: frame.rotation, timeStampNs: stamp)
        stamped.timeStamp = frame.timeStamp
        metal.renderFrame(stamped)
    }
}

#elseif canImport(AppKit)
import AppKit
import AVFoundation
import CoreMedia
import WebRTC

/// The streamed screen on macOS. Decoded frames go from libwebrtc's decode
/// thread straight into an `AVSampleBufferDisplayLayer` (hardware-decoded
/// frames are already `CVPixelBuffer`s, so nothing is copied): no rendering
/// on the main thread, which libwebrtc's `RTCMTLNSVideoView` does (its
/// texture uploads and drawable waits blocked the app's main thread). It
/// fills its bounds, so the owner sizes it to the video's aspect. `onSize`
/// reports the video's pixel size (main queue).
public final class ScreenVideoView: NSView {
    public var onSize: ((CGSize) -> Void)?
    /// Called on the main queue with each rendered frame's arrival time (perf).
    public var onFrame: (() -> Void)?
    private let display = AVSampleBufferDisplayLayer()
    private let sink: SampleBufferSink
    private let tap = FrameTap()
    private var track: VideoTrackBox?

    public override init(frame: NSRect) {
        sink = SampleBufferSink(renderer: display.sampleBufferRenderer)
        super.init(frame: frame)
        wantsLayer = true
        display.videoGravity = .resize
        display.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(display)
        sink.onSize = { [weak self] size in DispatchQueue.main.async { self?.onSize?(size) } }
        // One main hop pending at most (cmux#66083): while main is busy, frames add to a
        // count instead of queueing a block each; the hop reports every frame it carries.
        let ticks = tap.ticks
        tap.onFrame = { [weak self] in
            guard ticks.tick() else { return }
            DispatchQueue.main.async { for _ in 0 ..< ticks.take() { self?.onFrame?() } }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        display.frame = bounds
        CATransaction.commit()
    }

    /// Input goes to the view underneath (the owner's event view), never the renderer.
    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    public func attach(_ box: VideoTrackBox) {
        detach()
        track = box
        box.track.add(sink)
        box.track.add(tap)
    }

    /// Stops rendering the current track (the layer keeps its last picture).
    public func detach() {
        track?.track.remove(sink)
        track?.track.remove(tap)
        track = nil
    }

    deinit {
        track?.track.remove(sink)
        track?.track.remove(tap)
    }
}

#endif

#if canImport(UIKit) || canImport(AppKit)
/// libwebrtc's renderer callback (decode thread): each frame as a sample
/// buffer for the display layer, shown at once. Frames are pushed, not
/// pulled on a display link, and `DisplayImmediately` puts each one on the
/// next refresh, so a 120 fps stream presents at 120 Hz on a ProMotion
/// display with no frame rate hint (macOS has no 60 Hz cap to lift).
// crash-allow: `size`, `format` and `pool` are touched only on libwebrtc's one render thread; `onSize` is set before the sink is attached.
private final class SampleBufferSink: NSObject, RTCVideoRenderer, @unchecked Sendable {
    // @unchecked: `size` and `format` are touched only on libwebrtc's render thread.
    var onSize: (@Sendable (CGSize) -> Void)?
    private let renderer: AVSampleBufferVideoRenderer
    private var size = CGSize.zero
    private var format: CMVideoFormatDescription?
    private var pool: CVPixelBufferPool?

    init(renderer: AVSampleBufferVideoRenderer) {
        self.renderer = renderer
    }

    func setSize(_ size: CGSize) {}

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame, let pixelBuffer = pixelBuffer(of: frame) else { return }
        let pixels = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        if pixels != size {
            size = pixels
            onSize?(pixels)
        }
        if !(format.map { CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: pixelBuffer) } ?? false) {
            format = nil
            CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescriptionOut: &format)
        }
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: pixelBuffer, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        // No jitter buffer: when the layer has frames still waiting (it is not
        // ready for more), they are already late, so drop them and show this
        // one. `flush()` keeps the picture on screen; queueing would add
        // latency that never drains while the stream outpaces the display.
        if renderer.status == .failed || !renderer.isReadyForMoreMediaData { renderer.flush() }
        renderer.enqueue(sample)
    }

    /// The frame's pixels: the decoder's own buffer (hardware decode), else
    /// an I420 frame copied into a pooled NV12 buffer.
    private func pixelBuffer(of frame: RTCVideoFrame) -> CVPixelBuffer? {
        if let buffer = frame.buffer as? RTCCVPixelBuffer { return buffer.pixelBuffer }
        let i420 = frame.buffer.toI420()
        let width = Int(i420.width), height = Int(i420.height)
        if pool == nil || size != CGSize(width: width, height: height) {
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            ]
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &pool)
        }
        guard let pool, let out = pooledPixelBuffer(pool, limit: framePoolLimit) else { return nil }
        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        if let y = CVPixelBufferGetBaseAddressOfPlane(out, 0) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
            for row in 0 ..< height {
                memcpy(y + row * stride, i420.dataY + row * Int(i420.strideY), width)
            }
        }
        if let uv = CVPixelBufferGetBaseAddressOfPlane(out, 1)?.assumingMemoryBound(to: UInt8.self) {
            let stride = CVPixelBufferGetBytesPerRowOfPlane(out, 1)
            for row in 0 ..< (height + 1) / 2 {
                let u = i420.dataU + row * Int(i420.strideU), v = i420.dataV + row * Int(i420.strideV)
                let line = uv + row * stride
                for column in 0 ..< (width + 1) / 2 {
                    line[2 * column] = u[column]
                    line[2 * column + 1] = v[column]
                }
            }
        }
        return out
    }
}

import CoreVideo
import os

/// The most I420 copies the macOS sink keeps alive at once (cmux#66083). The display
/// layer flushes frames it is not ready for, so a few are in use; past this the frame is
/// dropped instead of the pool allocating another buffer.
let framePoolLimit = 8

/// A buffer from `pool`, or nil (drop the frame) when `limit` of its buffers are still held.
func pooledPixelBuffer(_ pool: CVPixelBufferPool, limit: Int) -> CVPixelBuffer? {
    let aux = [kCVPixelBufferPoolAllocationThresholdKey as String: limit] as CFDictionary
    var out: CVPixelBuffer?
    guard CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nil, pool, aux, &out) == kCVReturnSuccess else { return nil }
    return out
}

/// Frames counted for the main queue with at most one hop pending: `tick()` is true only
/// for the frame that should schedule the hop, and `take()` there returns every frame since.
final class FrameTicks: Sendable {
    private let pending = OSAllocatedUnfairLock(initialState: 0)

    func tick() -> Bool {
        pending.withLock { count in
            count += 1
            return count == 1
        }
    }

    func take() -> Int {
        pending.withLock { count in
            defer { count = 0 }
            return count
        }
    }
}

/// Counts frames without rendering them.
// crash-allow: `onFrame` is set once in the view's init, before the tap is attached to a track, and only read after.
private final class FrameTap: NSObject, RTCVideoRenderer, @unchecked Sendable {
    let ticks = FrameTicks()
    var onFrame: (() -> Void)?
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) { if frame != nil { onFrame?() } }
}
#endif
