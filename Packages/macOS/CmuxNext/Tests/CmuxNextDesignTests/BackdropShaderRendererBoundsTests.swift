import CoreGraphics
import Testing
@testable import CmuxNextDesign

@Suite("BackdropShaderRenderer bounds guards")
struct BackdropShaderRendererBoundsTests {
    @Test func rejectsNonFiniteZeroNegativeAndOversizedDrawableSizes() {
        #expect(BackdropShaderRenderer.validatedDrawableSize(SIMD2(0, 100)) == nil)
        #expect(BackdropShaderRenderer.validatedDrawableSize(SIMD2(100, 0)) == nil)
        #expect(BackdropShaderRenderer.validatedDrawableSize(SIMD2(-1, 100)) == nil)
        #expect(BackdropShaderRenderer.validatedDrawableSize(SIMD2(.nan, 100)) == nil)
        #expect(BackdropShaderRenderer.validatedDrawableSize(SIMD2(100, .infinity)) == nil)
        #expect(BackdropShaderRenderer.validatedDrawableSize(SIMD2(-.infinity, 100)) == nil)
        #expect(BackdropShaderRenderer.validatedDrawableSize(SIMD2(Float(BackdropShaderRenderer.maxTextureDimension + 1), 100)) == nil)

        let valid = BackdropShaderRenderer.validatedDrawableSize(SIMD2(1280, 720))
        #expect(valid == CGSize(width: 1280, height: 720))
    }

    @Test func rejectsInvalidAndOversizedStillDimensions() {
        #expect(BackdropShaderRenderer.validatedStillDimensions(width: 0, height: 64) == nil)
        #expect(BackdropShaderRenderer.validatedStillDimensions(width: 64, height: -4) == nil)
        #expect(BackdropShaderRenderer.validatedStillDimensions(width: BackdropShaderRenderer.maxTextureDimension + 1, height: 64) == nil)
        #expect(BackdropShaderRenderer.validatedStillDimensions(width: Int.max, height: 2) == nil)

        let valid = BackdropShaderRenderer.validatedStillDimensions(width: 320, height: 180)
        #expect(valid?.bytesPerRow == 1280)
        #expect(valid?.byteCount == 230_400)
    }
}
