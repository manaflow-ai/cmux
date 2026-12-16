@testable import CmuxNextRemoteView
import CoreVideo
import Foundation
import Metal
import QuartzCore
import Testing

/// Verifies steady-state 120 Hz Metal presentation schedules zero redundant `MainActor`
/// size-report hops and benchmarks per-frame YUV->RGB Metal command encoding on Apple Silicon.
@Suite("MetalPresenter120HzBenchTests")
struct MetalPresenter120HzBenchTests {
    /// 120 Hz frame budget in milliseconds (`1000 / 120`).
    private static let frameBudgetMs = 8.33

    @Test func steadyState120HzPresentSchedulesZeroRedundantMainActorHops() async throws {
        let presenter = try #require(MetalFramePresenter())
        var reportedSizes: [CGSize] = []
        presenter.onFrameSize = { reportedSizes.append($0) }

        let buffer1080 = try Self.makeNV12Buffer(width: 1920, height: 1080, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        let buffer720 = try Self.makeNV12Buffer(width: 1280, height: 720, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        // Present 120 consecutive 1080p frames (1 second at 120 Hz), flushing each so none coalesce in the mailbox.
        for index in 0..<120 {
            presenter.present(
                RemoteDecodedFrame(
                    pixelBuffer: buffer1080,
                    frame: UInt32(index),
                    tCaptureMicros: UInt64(index) * 8_333,
                    decodedAtNanos: DispatchTime.now().uptimeNanoseconds
                )
            )
            await presenter.flushRenderQueue()
        }
        // Only the very first frame changed size from .zero -> 1920x1080; the other 119 frames must schedule 0 MainActor hops.
        #expect(presenter.mainActorSizeHops == 1, "120 steady-state frames must schedule only 1 initial MainActor size hop (got \(presenter.mainActorSizeHops))")

        // Now switch resolution to 1280x720 for 60 frames: must trigger exactly 1 more MainActor hop.
        for index in 120..<180 {
            presenter.present(
                RemoteDecodedFrame(
                    pixelBuffer: buffer720,
                    frame: UInt32(index),
                    tCaptureMicros: UInt64(index) * 8_333,
                    decodedAtNanos: DispatchTime.now().uptimeNanoseconds
                )
            )
            await presenter.flushRenderQueue()
        }
        #expect(presenter.mainActorSizeHops == 2, "resolution change must schedule exactly 1 additional MainActor hop (got \(presenter.mainActorSizeHops))")

        // Let the two scheduled MainActor Tasks deliver `onFrameSize`.
        for _ in 0..<20 where reportedSizes.count < 2 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(reportedSizes == [CGSize(width: 1920, height: 1080), CGSize(width: 1280, height: 720)])
    }

    @Test func metalYUVEncode240Frames1080pStaysWellUnder120HzBudget() throws {
        let layer = CAMetalLayer()
        let renderer = try #require(MetalYUVRenderer(layer: layer))
        let device = try #require(layer.device)
        let targetDescriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 1920, height: 1080, mipmapped: false
        )
        targetDescriptor.usage = [.renderTarget, .shaderRead]
        let target = try #require(device.makeTexture(descriptor: targetDescriptor))
        let buffer = try Self.makeNV12Buffer(width: 1920, height: 1080, matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2)

        // Warmup pipeline + texture cache.
        for _ in 0..<8 {
            let cmd = try #require(renderer.commandQueue.makeCommandBuffer())
            #expect(renderer.encodeDraw(buffer, into: target, commands: cmd))
            cmd.commit()
            cmd.waitUntilCompleted()
        }

        let frames = 240
        let clock = ContinuousClock()
        var encodeUs: [Double] = []
        encodeUs.reserveCapacity(frames)
        for _ in 0..<frames {
            let cmd = try #require(renderer.commandQueue.makeCommandBuffer())
            let elapsed = clock.measure {
                #expect(renderer.encodeDraw(buffer, into: target, commands: cmd))
            }
            cmd.commit()
            encodeUs.append(Self.micros(elapsed))
        }
        // Drain GPU work before exiting test.
        let fence = try #require(renderer.commandQueue.makeCommandBuffer())
        fence.commit()
        fence.waitUntilCompleted()

        let stats = Self.percentiles(encodeUs)
        print(
            "BENCH-120HZ metal_yuv_encode_1080p frames=\(frames) "
                + "p50_us=\(String(format: "%.1f", stats.p50)) "
                + "p95_us=\(String(format: "%.1f", stats.p95)) "
                + "max_us=\(String(format: "%.1f", stats.max))"
        )
        #expect(stats.p95 / 1000.0 < Self.frameBudgetMs, "1080p Metal YUV encode p95 (\(stats.p95) us) must stay well under 8.33 ms 120 Hz budget")
    }

    @Test func conversionConstantsMatchAcrossMatricesAndRanges() throws {
        let bt709Video = try Self.makeNV12Buffer(
            width: 64, height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2
        )
        let bt601Full = try Self.makeNV12Buffer(
            width: 64, height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            matrix: nil
        )
        let bt2020Video = try Self.makeNV12Buffer(
            width: 64, height: 64,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020
        )
        #expect(MetalYUVRenderer.conversion(for: bt709Video) != MetalYUVRenderer.conversion(for: bt601Full))
        #expect(MetalYUVRenderer.conversion(for: bt709Video) != MetalYUVRenderer.conversion(for: bt2020Video))
        #expect(MetalYUVRenderer.conversion(for: bt601Full)[0] == 0)
        #expect(MetalYUVRenderer.conversion(for: bt709Video)[0] > 0)
    }

    private static func makeNV12Buffer(
        width: Int,
        height: Int,
        pixelFormat: OSType = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        matrix: CFString?
    ) throws -> CVPixelBuffer {
        var created: CVPixelBuffer?
        let attributes: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any],
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, pixelFormat, attributes as CFDictionary, &created
        )
        #expect(status == kCVReturnSuccess)
        let buffer = try #require(created)
        if let matrix {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        }
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        return buffer
    }

    private static func micros(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1_000_000.0 + Double(c.attoseconds) / 1_000_000_000_000.0
    }

    private static func percentiles(_ values: [Double]) -> (p50: Double, p95: Double, max: Double) {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return (0, 0, 0) }
        func pick(_ p: Double) -> Double {
            sorted[min(sorted.count - 1, Int((p * Double(sorted.count - 1)).rounded()))]
        }
        return (pick(0.50), pick(0.95), sorted.last ?? 0)
    }
}
