public import CmuxNextDesignTokens
import CoreImage
import CoreImage.CIFilterBuiltins

/// Applies one Core Image texture pass to a decoded backdrop, off the main actor
/// (``BackdropImageStore``).
nonisolated struct BackdropTextureRenderer {
    let context: CIContext

    /// `source` with `texture`'s pass, rendered into a bitmap; nil when `texture` is no pass or
    /// the pass fails (the caller keeps `source`).
    func render(_ source: CGImage, texture: BackdropTexture) -> CGImage? {
        guard texture.filter != .none, texture.strength > 0 else { return nil }
        let input = CIImage(cgImage: source)

        let output: CIImage?
        switch texture.filter {
        case .none:
            output = input
        case .orderedDither4x4, .orderedDither8x8:
            output = dither(input, strength: texture.strength)
        case .halftone:
            output = halftone(input, strength: texture.strength)
        case .grain:
            output = grain(input, strength: texture.strength)
        }
        guard let output else { return nil }
        // Rendered here, off the main actor: a lazy Core Image representation would make AppKit
        // render it (a GPU readback) in the main actor's commit.
        // concurrency-allow: only BackdropImageStore.load runs this, inside its Task.detached decode.
        return context.createCGImage(output.cropped(to: input.extent), from: input.extent)
    }

    private func dither(_ input: CIImage, strength: Double) -> CIImage? {
        // CIDither exposes only `inputImage` and `intensity` on macOS 14+ (no matrix size).
        let filter = CIFilter.dither()
        filter.inputImage = input
        filter.intensity = Float(strength)
        return filter.outputImage ?? input
    }

    private func halftone(_ input: CIImage, strength: Double) -> CIImage? {
        let filter = CIFilter.cmykHalftone()
        filter.inputImage = input
        filter.width = Float(2 + 10 * (1 - strength))
        filter.angle = 0
        filter.sharpness = Float(0.7 + strength * 0.3)
        return filter.outputImage?.cropped(to: input.extent) ?? input
    }

    private func grain(_ input: CIImage, strength: Double) -> CIImage? {
        guard let noise = CIFilter.randomGenerator().outputImage else { return input }
        let color = CIFilter.colorMatrix()
        color.inputImage = noise.cropped(to: input.extent)
        let amount = CGFloat(strength * 0.16)
        color.aVector = CIVector(x: 0, y: 0, z: 0, w: amount)
        color.biasVector = CIVector(x: 0.5, y: 0.5, z: 0.5, w: 0)
        guard let grain = color.outputImage else { return input }
        let blend = CIFilter.screenBlendMode()
        blend.inputImage = grain
        blend.backgroundImage = input
        return blend.outputImage?.cropped(to: input.extent) ?? input
    }
}
