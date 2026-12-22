import Foundation
import Metal

/// The list's shader pipeline, compiled once per device and shared by every renderer.
///
/// The shaders ship as source (`ListShaders`), and a compile from source runs tens of milliseconds. Done in each
/// renderer's init, it ran on the main thread while the first list frame waited. `prewarm()` compiles it off the
/// main thread as soon as a host knows it will draw a list; a renderer made while that compile runs waits for it
/// rather than compiling again.
public enum ListPipeline {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var built: [(device: MTLDevice, state: MTLRenderPipelineState)] = []
    nonisolated(unsafe) private static var warming = false
    /// Compiles done (tests: two renderers on one device compile once).
    nonisolated(unsafe) public private(set) static var compiles = 0

    /// Starts the compile on a background queue for the system device. Cheap to call again.
    public static func prewarm() {
        lock.lock()
        let start = !warming && built.isEmpty
        warming = true
        lock.unlock()
        guard start else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            guard let device = MTLCreateSystemDefaultDevice() else { return }
            _ = try? state(for: device)
        }
    }

    /// The pipeline for `device`, compiled now unless a compile already finished or is running (then this waits).
    static func state(for device: MTLDevice) throws -> MTLRenderPipelineState {
        lock.lock()
        defer { lock.unlock() }
        if let hit = built.first(where: { $0.device === device }) { return hit.state }
        let library = try device.makeLibrary(source: ListShaders.source, options: nil)
        let descriptor = MTLRenderPipelineDescriptor()
        descriptor.vertexFunction = library.makeFunction(name: "list_vertex")
        descriptor.fragmentFunction = library.makeFunction(name: "list_fragment")
        guard let attachment = descriptor.colorAttachments[0] else { throw ListPipelineError.noAttachment }
        attachment.pixelFormat = .bgra8Unorm
        attachment.isBlendingEnabled = true
        attachment.rgbBlendOperation = .add
        attachment.alphaBlendOperation = .add
        attachment.sourceRGBBlendFactor = .one
        attachment.sourceAlphaBlendFactor = .one
        attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
        attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        let state = try device.makeRenderPipelineState(descriptor: descriptor)
        compiles += 1
        built.append((device, state))
        return state
    }
}

enum ListPipelineError: Error { case noAttachment }
