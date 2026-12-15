import CoreGraphics
import CoreVideo
import Foundation
import Metal
import QuartzCore

/// Draws one NV12 frame into a `CAMetalLayer` drawable with a YUV to RGB
/// shader (1:1 pixels) in the frame's own colour: the YCbCr matrix the decoder
/// attached (BT.709, BT.601, BT.2020; untagged is BT.601, what every untagged
/// host sends), the range of its pixel format, and the layer colour-matched
/// from its primaries (sRGB, Display P3). Every call runs on `queue`, a serial
/// render queue off the main thread; `nextDrawable` may wait there for one of
/// the three drawables, never on the main thread.
nonisolated final class MetalYUVRenderer: @unchecked Sendable {
    // @unchecked: every mutable member (texture cache, reused render pass descriptor,
    // cached layer size/colour state, cached YUV conversion constants) is touched
    // only on `queue`; the rest is immutable after init.
    let queue = DispatchQueue(label: "cmux.remote-view.render", qos: .userInteractive)
    private let layer: CAMetalLayer
    let commandQueue: any MTLCommandQueue
    private let pipeline: any MTLRenderPipelineState
    private let textureCache: CVMetalTextureCache
    private let renderPass: MTLRenderPassDescriptor
    /// Cached colour primaries enum applied to `layer.colorspace` (nil before first frame).
    private var primariesKind: PrimariesKind?
    /// Cached drawable size written to `layer.drawableSize` (avoids per-frame Core Animation layer read).
    private var lastDrawableSize: CGSize = .zero
    /// Cached reported frame size so `MetalFramePresenter` only hops to `MainActor` on size changes.
    private var lastReportedSize: CGSize = .zero
    /// Cached YCbCr-to-RGB shader constants for `(pixelFormat, matrixKind)`.
    private var cachedConversion: (format: OSType, matrix: MatrixKind, constants: SIMD8<Float>)?

    private enum PrimariesKind: Equatable {
        case sRGB
        case displayP3
        case bt2020

        var colorSpaceName: CFString {
            switch self {
            case .sRGB: CGColorSpace.sRGB
            case .displayP3: CGColorSpace.displayP3
            case .bt2020: CGColorSpace.itur_2020_sRGBGamma
            }
        }
    }

    private enum MatrixKind: Equatable {
        case bt601
        case bt709
        case bt2020
    }

    init?(layer: CAMetalLayer) {
        guard let device = layer.device ?? MTLCreateSystemDefaultDevice(),
              let commandQueue = device.makeCommandQueue(),
              let pipeline = Self.makePipeline(device: device) else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess,
              let cache else { return nil }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        layer.device = device
        self.layer = layer
        self.commandQueue = commandQueue
        self.pipeline = pipeline
        textureCache = cache
        renderPass = pass
    }

    /// Draws `frame` and presents it at the next refresh. Returns whether it drew, plus the new
    /// pixel size only when the frame size changed from the last presented frame.
    func renderFrame(_ frame: RemoteDecodedFrame) -> (rendered: Bool, changedSize: CGSize?) {
        prepareLayer(for: frame)
        guard let drawable = layer.nextDrawable() else { return (false, nil) }
        return renderFrame(frame, into: drawable)
    }

    /// Sizes the layer's drawables and sets its colour space for `frame`. True when either changed, so a
    /// drawable taken before this call (a display link's) is the old size.
    @discardableResult
    func prepareLayer(for frame: RemoteDecodedFrame) -> Bool {
        let buffer = frame.pixelBuffer
        let size = CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer))
        let framePrimaries = Self.primariesKind(for: buffer)
        guard lastDrawableSize != size || primariesKind != framePrimaries else { return false }
        // An explicit transaction: this thread has no run loop to commit an implicit one.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if lastDrawableSize != size {
            lastDrawableSize = size
            layer.drawableSize = size
        }
        if primariesKind != framePrimaries {
            primariesKind = framePrimaries
            layer.colorspace = CGColorSpace(name: framePrimaries.colorSpaceName)
        }
        CATransaction.commit()
        return true
    }

    /// Draws `frame` into `drawable` (the layer's, sized by ``prepareLayer(for:)``) and presents it. Returns
    /// whether it drew, plus the new pixel size only when the frame size changed from the last presented frame.
    func renderFrame(_ frame: RemoteDecodedFrame, into drawable: any CAMetalDrawable) -> (rendered: Bool, changedSize: CGSize?) {
        let buffer = frame.pixelBuffer
        guard let commands = commandQueue.makeCommandBuffer(),
              encodeDraw(buffer, into: drawable.texture, commands: commands) else { return (false, nil) }
        if let onPresented = frame.onPresented {
            // The viewer's Present stage: when the picture reached the glass (host time in
            // seconds, the `DispatchTime` uptime base), in microseconds. macOS reports 0 for a
            // drawable whose present time it did not record (the first one on a layer just
            // sized, a window not on screen); that 0 is passed on as is, so the viewer's own
            // stage timings still get the frame (RemoteDecodePipeline).
            drawable.addPresentedHandler { shown in
                onPresented(UInt64(max(0, shown.presentedTime) * 1_000_000))
            }
        }
        commands.present(drawable)
        commands.commit()
        let size = frame.pixelSize
        if size != lastReportedSize {
            lastReportedSize = size
            return (true, size)
        }
        return (true, nil)
    }

    /// Draws `frame` and presents it at the next refresh. Returns false when
    /// the frame could not be drawn (no drawable within the layer's timeout,
    /// or a plane that does not map to a texture).
    func render(_ frame: RemoteDecodedFrame) -> Bool {
        renderFrame(frame).rendered
    }

    /// Encodes the YUV to RGB draw of `buffer` into `target` (BGRA8, the buffer's size) on
    /// `commands`; the caller presents or reads back and commits. False when a plane does not
    /// map to a texture.
    func encodeDraw(_ buffer: CVPixelBuffer, into target: any MTLTexture, commands: any MTLCommandBuffer) -> Bool {
        guard CVPixelBufferGetPlaneCount(buffer) == 2,
              let luma = texture(buffer, plane: 0, format: .r8Unorm),
              let chroma = texture(buffer, plane: 1, format: .rg8Unorm) else { return false }
        renderPass.colorAttachments[0].texture = target
        defer { renderPass.colorAttachments[0].texture = nil }
        guard let encoder = commands.makeRenderCommandEncoder(descriptor: renderPass),
              let lumaTexture = CVMetalTextureGetTexture(luma),
              let chromaTexture = CVMetalTextureGetTexture(chroma) else { return false }
        var conversion = conversionConstants(for: buffer)
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(lumaTexture, index: 0)
        encoder.setFragmentTexture(chromaTexture, index: 1)
        encoder.setFragmentBytes(&conversion, length: MemoryLayout<SIMD8<Float>>.size, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        // The cache textures must outlive the GPU's reads.
        let retained = RetainedTextures(luma: luma, chroma: chroma)
        commands.addCompletedHandler { _ in retained.release() }
        return true
    }

    /// Cached shader constants for `buffer`: avoids per-frame `CFString -> String` bridging and
    /// floating-point recomputation when format and matrix are unchanged across 120 Hz frames.
    private func conversionConstants(for buffer: CVPixelBuffer) -> SIMD8<Float> {
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let matrix = Self.matrixKind(for: buffer)
        if let cached = cachedConversion, cached.format == format, cached.matrix == matrix {
            return cached.constants
        }
        let constants = Self.conversion(fullRange: format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, matrix: matrix)
        cachedConversion = (format, matrix, constants)
        return constants
    }

    /// The shader's YCbCr to RGB constants for `buffer`: luma offset and scale, chroma scale,
    /// then Cr to R, Cb to G, Cr to G and Cb to B (`rv_fragment`'s `k`).
    static func conversion(for buffer: CVPixelBuffer) -> SIMD8<Float> {
        let fullRange = CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        return conversion(fullRange: fullRange, matrix: matrixKind(for: buffer))
    }

    private static func conversion(fullRange: Bool, matrix: MatrixKind) -> SIMD8<Float> {
        let (kr, kb): (Float, Float) = switch matrix {
        case .bt709: (0.2126, 0.0722)
        case .bt2020: (0.2627, 0.0593)
        case .bt601: (0.299, 0.114)
        }
        let kg = 1 - kr - kb
        return SIMD8(
            fullRange ? 0 : 16 / 255, fullRange ? 1 : 255 / 219, fullRange ? 1 : 255 / 224,
            2 * (1 - kr), 2 * kb * (1 - kb) / kg, 2 * kr * (1 - kr) / kg, 2 * (1 - kb), 0)
    }

    /// The layer's colour space for a stream's primaries: Display P3 for P3 D65, BT.2020 for
    /// BT.2020, else sRGB (BT.709 primaries, which every untagged host sends).
    static func colorSpaceName(primaries: String) -> CFString {
        if primaries == kCVImageBufferColorPrimaries_P3_D65 as String { CGColorSpace.displayP3 }
        else if primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String { CGColorSpace.itur_2020_sRGBGamma }
        else { CGColorSpace.sRGB }
    }

    private static func primariesKind(for buffer: CVPixelBuffer) -> PrimariesKind {
        guard let raw = CVBufferCopyAttachment(buffer, kCVImageBufferColorPrimariesKey, nil) else { return .sRGB }
        if CFEqual(raw, kCVImageBufferColorPrimaries_P3_D65) { return .displayP3 }
        if CFEqual(raw, kCVImageBufferColorPrimaries_ITU_R_2020) { return .bt2020 }
        return .sRGB
    }

    private static func matrixKind(for buffer: CVPixelBuffer) -> MatrixKind {
        guard let raw = CVBufferCopyAttachment(buffer, kCVImageBufferYCbCrMatrixKey, nil) else { return .bt601 }
        if CFEqual(raw, kCVImageBufferYCbCrMatrix_ITU_R_709_2) { return .bt709 }
        if CFEqual(raw, kCVImageBufferYCbCrMatrix_ITU_R_2020) { return .bt2020 }
        return .bt601
    }

    static func attachment(_ buffer: CVPixelBuffer, _ key: CFString) -> String? {
        CVBufferCopyAttachment(buffer, key, nil) as? String
    }

    private func texture(_ buffer: CVPixelBuffer, plane: Int, format: MTLPixelFormat) -> CVMetalTexture? {
        var texture: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, buffer, nil, format,
            CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane),
            plane, &texture)
        return status == kCVReturnSuccess ? texture : nil
    }

    static func makePipeline(device: any MTLDevice) -> (any MTLRenderPipelineState)? {
        guard let library = try? device.makeLibrary(source: shaderSource, options: nil),
              let vertex = library.makeFunction(name: "rv_vertex"),
              let fragment = library.makeFunction(name: "rv_fragment") else { return nil }
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = vertex
        descriptor.fragmentFunction = fragment
        descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? device.makeRenderPipelineState(descriptor: descriptor)
    }

    /// A full-screen triangle; luma sampled nearest (1:1 pixels keep text
    /// exact), chroma linear (it is half resolution).
    static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct VOut { float4 position [[position]]; float2 uv; };
    vertex VOut rv_vertex(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        VOut out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }
    fragment float4 rv_fragment(VOut in [[stage_in]],
                                texture2d<float> luma [[texture(0)]],
                                texture2d<float> chroma [[texture(1)]],
                                constant float *k [[buffer(0)]]) {
        // k: luma offset, luma scale, chroma scale, Cr to R, Cb to G, Cr to G, Cb to B.
        constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
        constexpr sampler smooth(filter::linear, address::clamp_to_edge);
        float y = (luma.sample(nearest, in.uv).r - k[0]) * k[1];
        float2 c = (chroma.sample(smooth, in.uv).rg - 128.0 / 255.0) * k[2];
        float3 rgb = float3(y + k[3] * c.y,
                            y - k[4] * c.x - k[5] * c.y,
                            y + k[6] * c.x);
        return float4(saturate(rgb), 1.0);
    }
    """
}

/// Keeps the two cache textures alive until the command buffer completes (inline slots: no heap Array).
private nonisolated final class RetainedTextures: @unchecked Sendable {
    // @unchecked: written once at init, cleared once by the completion handler.
    private var luma: CVMetalTexture?
    private var chroma: CVMetalTexture?

    init(luma: CVMetalTexture, chroma: CVMetalTexture) {
        self.luma = luma
        self.chroma = chroma
    }

    func release() {
        luma = nil
        chroma = nil
    }
}
