// Offscreen frames that do not hold the calling thread: a held row's menu preview and drag image
// (`ListSurface.renderRowsLater`, `MetalListView+HoldImages`).
import Foundation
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
        let slotWaiter = slotWaiter
        commands.addCompletedHandler { buffer in
            done(buffer.status == .completed ? texture : nil)
            semaphore.signal()
            slotWaiter.freed()
        }
        commands.commit()
        return true
    }

    /// Calls `body` once, on the completion thread of the next frame to free a GPU slot, or at once when one is free
    /// now (it freed while this was being asked).
    func whenSlotFrees(_ body: @escaping () -> Void) {
        slotWaiter.wait(body)
        if inFlight.wait(timeout: .now()) == .success {
            inFlight.signal()
            slotWaiter.freed()
        }
    }
}

/// One caller waiting for a GPU slot, told once from whichever thread frees one.
final class ListSlotWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: (() -> Void)?

    func wait(_ body: @escaping () -> Void) {
        lock.lock()
        waiting = body
        lock.unlock()
    }

    func freed() {
        lock.lock()
        let body = waiting
        waiting = nil
        lock.unlock()
        body?()
    }
}
