import Foundation
import Metal
import os

/// The list's shader pipeline, compiled once per device for every list given this cache.
///
/// The shaders ship as source (`ListShaders`), and a compile from source runs tens of milliseconds. Done in each
/// renderer's init, it ran on the main thread while the first list frame waited. A host makes one cache when it
/// starts, calls `prewarm()` as soon as it knows it will draw a list, and passes the cache to each list it makes
/// (`MetalListView(presenter:motion:pipelines:)`). A renderer made while the prewarm runs waits for it rather
/// than compiling again. A list made without one gets its own cache and compiles for itself.
public final class ListPipelineCache: Sendable {
    private struct State {
        var built: [(device: any MTLDevice, state: any MTLRenderPipelineState)] = []
        var warming = false
        var compiles = 0
        var cornersWarmed = false
    }

    // Held across a compile, so a renderer made while the prewarm compiles waits for it instead of compiling again.
    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// Compiles done (tests: two lists given one cache compile once).
    public var compiles: Int { lock.withLock { $0.compiles } }

    /// Whether the prewarm has made the continuous corner field (`ListContinuousCorner.field`).
    public var cornersWarmed: Bool { lock.withLock { $0.cornersWarmed } }

    /// Starts the compile on a background queue for the system device. Cheap to call again.
    public func prewarm() {
        let start = lock.withLock { state -> Bool in
            let start = !state.warming && state.built.isEmpty
            state.warming = true
            return start
        }
        guard start else { return }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            guard let device = MTLCreateSystemDefaultDevice() else { return }
            _ = try? state(for: device)
            // The continuous corner field, made once per process on first use: the first frame that drew a continuous
            // corner made it on the main thread, about 70 ms of that frame's encode (the phone's open at c761c8b7:
            // the first frame's encode 69 to 75 ms, the open's longest frame 410 to 623 ms against the UIKit list's
            // 352 to 430).
            _ = ListContinuousCorner.field.count
            lock.withLock { $0.cornersWarmed = true }
        }
    }

    /// The pipeline for `device`, compiled now unless a compile already finished or is running (then this waits).
    func state(for device: any MTLDevice) throws -> any MTLRenderPipelineState {
        try lock.withLock { state in
            if let hit = state.built.first(where: { $0.device === device }) { return hit.state }
            let made = try Self.compile(for: device)
            state.compiles += 1
            state.built.append((device, made))
            return made
        }
    }

    private static func compile(for device: any MTLDevice) throws -> any MTLRenderPipelineState {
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
        return try device.makeRenderPipelineState(descriptor: descriptor)
    }
}

enum ListPipelineError: Error { case noAttachment }
