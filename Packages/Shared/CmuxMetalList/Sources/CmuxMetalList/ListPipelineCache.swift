import Foundation
import Metal

/// The list's shader pipeline, compiled once per device for every list given this cache.
///
/// The shaders ship as source (`ListShaders`), and a compile from source runs tens of milliseconds. Done in each
/// renderer's init, it ran on the main thread while the first list frame waited. A host makes one cache when it
/// starts, calls `prewarm()` as soon as it knows it will draw a list, and passes the cache to each list it makes
/// (`MetalListView(presenter:motion:pipelines:)`). A renderer made while the prewarm runs waits for it rather
/// than compiling again. A list made without one gets its own cache and compiles for itself.
public final class ListPipelineCache: @unchecked Sendable {
    // @unchecked: every stored var below is read and written only under `lock`.
    private let lock = NSLock()
    private var built: [(device: MTLDevice, state: MTLRenderPipelineState)] = []
    private var warming = false
    private var compileCount = 0

    public init() {}

    /// Compiles done (tests: two lists given one cache compile once).
    public var compiles: Int {
        lock.lock()
        defer { lock.unlock() }
        return compileCount
    }

    /// Starts the compile on a background queue for the system device. Cheap to call again.
    public func prewarm() {
        lock.lock()
        let start = !warming && built.isEmpty
        warming = true
        lock.unlock()
        guard start else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            guard let device = MTLCreateSystemDefaultDevice() else { return }
            _ = try? state(for: device)
        }
    }

    /// The pipeline for `device`, compiled now unless a compile already finished or is running (then this waits).
    func state(for device: MTLDevice) throws -> MTLRenderPipelineState {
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
        compileCount += 1
        built.append((device, state))
        return state
    }
}

enum ListPipelineError: Error { case noAttachment }
