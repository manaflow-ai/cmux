import AVFoundation
import QuartzCore
import CoreMedia
import Foundation
import os
import VideoToolbox

private let log = Logger(subsystem: "dev.cmux.mobile", category: "browser-stream")

/// Hardware H.264 decode (VideoToolbox) of a streamed browser tab into an
/// `AVSampleBufferDisplayLayer`, on one serial queue. A frame that cannot be
/// decoded (no keyframe yet, a lost reference) asks for a keyframe and skips
/// to it.
public final class BrowserVideoDecoder: @unchecked Sendable {
    /// One shown frame: when it was captured relative to now, and decode time.
    public struct Shown: Sendable {
        public var frame: UInt32
        /// Capture on the Mac to decoded on the phone, when the clock is known.
        public var latencyMicros: Int64?
        public var decodeMicros: UInt32
        public var bytes: Int
        public var width: Int32
        public var height: Int32
        /// Decoded while the decoder was frozen: held, not drawn (`setFrozen`).
        public var held = false
    }

    public let layer: AVSampleBufferDisplayLayer
    private let queue = DispatchQueue(label: "dev.cmux.mobile.browser-decode", qos: .userInteractive)
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var sps: Data?
    private var pps: Data?
    private var needKeyframe = true
    /// Frames skipped while waiting for a keyframe (diagnostics).
    private var skipped = 0
    private var lastPixels: CVPixelBuffer?
    /// The layer holds its picture (`setFrozen`).
    private var frozen = false
    /// The newest picture decoded while frozen, drawn when the decoder thaws.
    private var heldPixels: CVPixelBuffer?
    /// Asks the host for a keyframe.
    public var requestKeyframe: @Sendable () -> Void = {}
    /// The stream clock (to measure decode time and latency).
    public var now: @Sendable () -> UInt64 = { 0 }
    /// After each shown frame, on the decode queue.
    public var shown: @Sendable (Shown) -> Void = { _ in }
    /// The page's color at its top edge, filling the area between the page and the top of the
    /// screen (under the toolbar). It takes each frame's color in the same Core Animation
    /// transaction as the frame is handed to `layer`, on the decode queue, so a page that
    /// changes its background never shows one frame's color over another frame's page.
    public let topEdge: CALayer = {
        let edge = CALayer()
        edge.backgroundColor = CGColor(gray: 0, alpha: 1)
        return edge
    }()
    /// The top edge's color changed (quantized, so not on every frame), on the decode queue:
    /// the toolbar reads it for its own light or dark.
    public var topColorChanged: @Sendable (CGColor) -> Void = { _ in }
    private var lastTopKey: UInt32?

    /// Draws a picture on the layer once the host has laid the layer out for it.
    public typealias Draw = @Sendable () -> Void
    /// A picture of a new pixel size is ready (on the decode queue): the host calls `draw` on
    /// the main thread and lays the layer out for the new size in that same turn, so the
    /// picture never shows in the frame laid out for the previous size (I30: the old
    /// picture fitted, shrunk in both dimensions, into the keyboard-shortened page).
    /// `pictureSize` becomes the new size only in `draw`: a layout before it (the keyboard's
    /// rise lays the page out every frame) keeps the frame of the picture still on the layer.
    /// The layer draws an enqueued picture a frame or more after the layout commits, so
    /// `previous` (the picture on the layer until now; nil before the first) is for the host
    /// to hold in its frame until the layer shows the new one.
    public typealias PictureResize = @Sendable (_ pixels: CGSize, _ previous: PictureImage?, _ draw: @escaping Draw) -> Void
    /// A shown picture as an image, for the host to hold over the layer.
    public struct PictureImage: @unchecked Sendable {
        public let image: CGImage
        /// Its pixel size.
        public var size: CGSize { CGSize(width: image.width, height: image.height) }
    }
    private struct Shared {
        var resize: PictureResize?
        /// The picture on the layer (set as it draws).
        var size: CGSize?
    }
    private let shared = OSAllocatedUnfairLock(initialState: Shared())
    /// The pixel size of the picture on the layer (nil before the first one).
    public var pictureSize: CGSize? { shared.withLock { $0.size } }
    /// Sets (or clears) the host's layout hook for a picture of a new size.
    public func setPictureResize(_ resize: PictureResize?) { shared.withLock { $0.resize = resize } }
    /// A new-size picture waits for the host's layout: pictures decoded meanwhile wait too
    /// (only the newest), so none reaches the layer before the layout.
    private var awaitingLayout = false
    private var waitingPixels: CVPixelBuffer?
    /// The newest picture's size drawn or handed to the host (decode queue).
    private var offeredSize: CGSize?
    /// The newest picture drawn or handed to the host (decode queue).
    private var offeredPixels: CVPixelBuffer?

    public init(layer: AVSampleBufferDisplayLayer = AVSampleBufferDisplayLayer()) {
        self.layer = layer
        layer.videoGravity = .resizeAspect
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// Decodes and shows `accessUnit` (Annex-B).
    public func submit(frame: UInt32, accessUnit: Data, keyframe: Bool, receivedMicros: UInt64, ageMicros: Int64?) {
        queue.async { [self] in
            decode(frame: frame, accessUnit: accessUnit, keyframe: keyframe, received: receivedMicros, age: ageMicros)
        }
    }

    /// The last decoded picture (grid cards).
    public func lastPicture(_ done: @escaping @Sendable (CVPixelBuffer?) -> Void) {
        queue.async { [self] in done(lastPixels) }
    }

    /// Freezes the shown picture (Safari's still tab frame while a tab zooms to,
    /// rests on and grows back from the tab grid): pictures still decode, so
    /// references stay whole and `shown` still hears them (the stall watchdog),
    /// but the layer and `lastPicture` keep the picture shown at the freeze.
    /// Thawing draws the newest picture decoded meanwhile at once.
    /// `thawed` hears (on the decode queue) whether thawing drew a held picture.
    public func setFrozen(_ frozen: Bool, thawed: @escaping @Sendable (_ drewHeld: Bool) -> Void = { _ in }) {
        queue.async { [self] in
            guard self.frozen != frozen else { return }
            self.frozen = frozen
            guard !frozen else { return }
            guard let held = heldPixels else {
                // The layer may have lost its picture meanwhile (flushed in the background).
                if let lastPixels { show(lastPixels) }
                return thawed(false)
            }
            heldPixels = nil
            lastPixels = held
            show(held)
            thawed(true)
        }
    }

    /// Draws the last picture again (the app came back while the decoder holds a
    /// frame: iOS may have flushed the layer in the background, and a frozen
    /// decoder draws nothing new until it thaws).
    public func redrawLastPicture() {
        queue.async { [self] in if let lastPixels { show(lastPixels) } }
    }

    /// Drops the decoder (link gone, or the page stalled); the next keyframe
    /// starts it again.
    public func reset() {
        queue.async { [self] in dropSession() }
    }

    private func dropSession() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
        sps = nil
        pps = nil
        needKeyframe = true
    }

    /// Tests: invalidate the session under the decoder, as iOS does to a
    /// decoder while the app is in the background.
    func invalidateSessionForTesting() {
        queue.sync { if let session { VTDecompressionSessionInvalidate(session) } }
    }

    private func decode(frame: UInt32, accessUnit: Data, keyframe: Bool, received: UInt64, age: Int64?) {
        let unit = AnnexBAccessUnit(accessUnit)
        if let sps = unit.sps, let pps = unit.pps, sps != self.sps || pps != self.pps || session == nil {
            guard makeSession(sps: sps, pps: pps) else { return }
        }
        if needKeyframe, !unit.isIDR {
            skipped += 1
            if skipped.nonzeroBitCount == 1 {
                log.info("skipped \(self.skipped) frames waiting for a keyframe (frame \(frame), keyframe flag \(keyframe))")
            }
            return
        }
        guard let session, let format, !unit.units.isEmpty else {
            if !unit.isIDR { requestKeyframe() }
            return
        }
        let avcc = unit.avcc
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: avcc.count, flags: 0, blockBufferOut: &block) == noErr,
            let block else { return }
        _ = avcc.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count) }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size,
            sampleBufferOut: &sample) == noErr, let sample else { return }
        let started = now()
        var shownPixels: CVPixelBuffer?
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr { shownPixels = image }
        }
        guard status == noErr, let pixels = shownPixels else {
            log.error("decode failed (\(status)) on frame \(frame); asking for a keyframe")
            // The session itself may be what failed (iOS invalidates a decoder
            // while the app is in the background, kVTInvalidSessionErr): the
            // next keyframe starts a new one, so a dead session never turns
            // every keyframe into another request.
            dropSession()
            requestKeyframe()
            return
        }
        needKeyframe = false
        skipped = 0
        if frozen {
            heldPixels = pixels
        } else {
            lastPixels = pixels
            show(pixels)
        }
        let done = now()
        let decodeMicros = UInt32(clamping: done >= started ? done - started : 0)
        let latency = Self.latencyMicros(age: age, received: received, done: done)
        var picture = Shown(frame: frame, latencyMicros: latency, decodeMicros: decodeMicros, bytes: accessUnit.count,
                            width: Int32(CVPixelBufferGetWidth(pixels)), height: Int32(CVPixelBufferGetHeight(pixels)))
        picture.held = frozen
        shown(picture)
    }

    /// Capture-to-shown latency: the frame's age when it arrived plus the time
    /// since. Nil when it cannot be known. The stream clock reads 0 once the
    /// connection is gone (`now` holds it weakly), which is earlier than
    /// `received`: the unsigned difference then wrapped, clamped to
    /// `Int64.max`, and adding the age trapped on overflow (TestFlight crash
    /// AN2IpAo8i1J9psM-5eqCAks, INTERNAL 20261110000821).
    static func latencyMicros(age: Int64?, received: UInt64, done: UInt64) -> Int64? {
        guard let age, done >= received else { return nil }
        let (sum, overflow) = age.addingReportingOverflow(Int64(clamping: done - received))
        return overflow ? nil : sum
    }

    private func makeSession(sps: Data, pps: Data) -> Bool {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        var description: CMFormatDescription?
        let status = sps.withUnsafeBytes { s in
            pps.withUnsafeBytes { p in
                let pointers = [s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
            }
        }
        guard status == noErr, let description else {
            log.error("bad parameter sets (\(status))")
            return false
        }
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        var created: VTDecompressionSession?
        let made = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: description, decoderSpecification: nil,
            imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &created)
        guard made == noErr, let created else {
            log.error("no decoder (\(made))")
            return false
        }
        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = created
        format = description
        self.sps = sps
        self.pps = pps
        needKeyframe = true
        return true
    }

    /// Draws `pixels`, or, when its size differs from the picture on the layer, hands it to
    /// the host to lay the layer out first (`setPictureResize`). On the decode queue.
    private func show(_ pixels: CVPixelBuffer) {
        if awaitingLayout {
            waitingPixels = pixels
            return
        }
        let size = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        let previous = offeredPixels
        offeredPixels = pixels
        guard size != offeredSize else { return enqueue(pixels) }
        offeredSize = size
        let picture = Picture(pixels: pixels)
        // The layer's picture is this size from its draw on, not before (the host may lay the
        // layer out meanwhile, for the picture still on it).
        let draw: Draw = { [self] in
            shared.withLock { $0.size = size }
            enqueue(picture.pixels)
        }
        guard let resize = shared.withLock({ $0.resize }) else { return draw() }
        awaitingLayout = true
        resize(size, previous.flatMap(Self.image)) { [self] in
            draw()
            queue.async { [self] in
                awaitingLayout = false
                guard let next = waitingPixels else { return }
                waitingPixels = nil
                // A newer picture of yet another size lays the layer out again.
                show(next)
            }
        }
    }

    /// `pixels` as an image (only when the picture's size changes: the keyboard shows or hides).
    private static func image(_ pixels: CVPixelBuffer) -> PictureImage? {
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(pixels, options: nil, imageOut: &image) == noErr, let image else { return nil }
        return PictureImage(image: image)
    }

    /// A decoded picture handed to the main thread for one draw (the layer's renderer
    /// takes pictures from any thread; nothing else touches it there).
    private struct Picture: @unchecked Sendable { let pixels: CVPixelBuffer }
    /// A layer handed to the main thread (only touched there).
    private struct LayerBox: @unchecked Sendable { let layer: CALayer }

    private func enqueue(_ pixels: CVPixelBuffer) {
        var description: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescriptionOut: &description)
        guard let description else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixels, formatDescription: description,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0 {
            let dictionary = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed { renderer.flush() }
        // TODO(stream-top-color): when the Mac sends each frame's page background with the frame
        // (a field beside the access unit in RemoteBrowserWire), use that value here instead of
        // sampling the picture; it is exact where a page's top row is an image.
        if let color = Self.topColor(of: pixels) {
            renderer.enqueue(sample)
            // The edge layer is in the app's view tree. Changing it in a transaction
            // committed on this decode queue laid out the app's windows off the main thread,
            // and Auto Layout aborted the app (_AssertAutoLayoutOnAllowedThreadsOnly from enqueue).
            let edge = LayerBox(layer: topEdge)
            let cgColor = color.cgColor
            DispatchQueue.main.async {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                edge.layer.backgroundColor = cgColor
                CATransaction.commit()
            }
            let key = color.key
            if key != lastTopKey {
                lastTopKey = key
                topColorChanged(color.cgColor)
            }
        } else {
            renderer.enqueue(sample)
        }
    }

    /// A color read from a decoded picture, 0...1 per channel.
    struct TopColor: Equatable {
        var red: Double
        var green: Double
        var blue: Double
        var cgColor: CGColor { CGColor(srgbRed: red, green: green, blue: blue, alpha: 1) }
        /// 5 bits per channel: a change smaller than that is the same color to the toolbar.
        var key: UInt32 {
            func q(_ v: Double) -> UInt32 { UInt32(max(0, min(31, (v * 31).rounded()))) }
            return q(red) << 10 | q(green) << 5 | q(blue)
        }
    }

    /// The page's color along its top: the median of a few samples across the picture's second
    /// row (the first can carry an encoder's edge), in the 4:2:0 bi-planar video-range format
    /// the decoder makes (BT.709 unless the picture says BT.601). Nil for another format.
    static func topColor(of pixels: CVPixelBuffer) -> TopColor? {
        guard CVPixelBufferGetPixelFormatType(pixels) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              CVPixelBufferGetPlaneCount(pixels) == 2 else { return nil }
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        guard width >= 8, height >= 4 else { return nil }
        CVPixelBufferLockBaseAddress(pixels, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixels, .readOnly) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 0),
              let cBase = CVPixelBufferGetBaseAddressOfPlane(pixels, 1) else { return nil }
        let yRow = yBase.advanced(by: 2 * CVPixelBufferGetBytesPerRowOfPlane(pixels, 0)).assumingMemoryBound(to: UInt8.self)
        let cRow = cBase.advanced(by: CVPixelBufferGetBytesPerRowOfPlane(pixels, 1)).assumingMemoryBound(to: UInt8.self)
        let bt601 = (CVBufferCopyAttachment(pixels, kCVImageBufferYCbCrMatrixKey, nil) as? String)
            == (kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String)
        var samples: [TopColor] = []
        for i in 1...7 {
            let x = (width * i / 8) & ~1
            samples.append(rgb(y: yRow[x], cb: cRow[x], cr: cRow[x + 1], bt601: bt601))
        }
        // Per channel median: a logo or a word in the top row does not tint the edge.
        func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
        return TopColor(red: median(samples.map(\.red)), green: median(samples.map(\.green)), blue: median(samples.map(\.blue)))
    }

    /// Video-range Y'CbCr to sRGB-encoded RGB (the encoder's values, no transfer change).
    static func rgb(y: UInt8, cb: UInt8, cr: UInt8, bt601: Bool) -> TopColor {
        let yy = (Double(y) - 16) / 219, pb = (Double(cb) - 128) / 224, pr = (Double(cr) - 128) / 224
        let (kr, kb) = bt601 ? (0.299, 0.114) : (0.2126, 0.0722)
        let r = yy + 2 * (1 - kr) * pr
        let b = yy + 2 * (1 - kb) * pb
        let g = (yy - kr * r - kb * b) / (1 - kr - kb)
        func clamp(_ v: Double) -> Double { max(0, min(1, v)) }
        return TopColor(red: clamp(r), green: clamp(g), blue: clamp(b))
    }
}
