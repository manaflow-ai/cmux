// Offscreen frames that do not hold the calling thread: a held row's menu preview and drag image
// (`ListSurface.renderRowsLater`, `MetalListView+HoldImages`).
import Metal
import QuartzCore

extension ListRenderer {
    /// Renders a frame into a new texture without waiting for the GPU: `done` gets the texture (nil: the GPU failed it)
    /// on the GPU's completion thread. Returns false, and starts nothing, when the frame cannot start at once (three
    /// frames in flight, no texture or command buffer): the caller asks again later and never waits here. The frame is
    /// built and encoded on the calling thread, as `renderOffscreen`'s.
    func renderOffscreenLater(_ job: ListRenderJob, pixelWidth: Int, pixelHeight: Int,
                              done: @escaping (MTLTexture?) -> Void) -> Bool {
        guard inFlight.wait(timeout: .now()) == .success else { return false }
        apply(job.settings)
        if job.scale != atlas.scale { atlas.reset(scale: job.scale) }
        build(job.frame, scale: Float(job.scale), pictures: job.pictures)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: max(1, pixelWidth),
                                                                  height: max(1, pixelHeight), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        #if os(macOS)
        descriptor.storageMode = device.hasUnifiedMemory ? .shared : .managed
        #else
        descriptor.storageMode = .shared
        #endif
        guard let texture = device.makeTexture(descriptor: descriptor), let commands = queue.makeCommandBuffer(),
              encode(into: texture, commands: commands) else {
            inFlight.signal()
            return false
        }
        #if os(macOS)
        if texture.storageMode == .managed, let blit = commands.makeBlitCommandEncoder() {
            blit.synchronize(resource: texture)
            blit.endEncoding()
        }
        #endif
        let semaphore = inFlight
        commands.addCompletedHandler { buffer in
            done(buffer.status == .completed ? texture : nil)
            semaphore.signal()
        }
        commands.commit()
        return true
    }
}
