@testable import CmuxMetalList
import CmuxMetalListCore
import Foundation
import Metal
import Testing

/// Each renderer compiled the shaders from source in its init, on the main thread, before the first frame (the
/// iPhone list's open waited on it). The pipeline is compiled once per device, and a prewarm does it off the main
/// thread.
@Suite struct ListPipelineTests {
    @Test func renderersOnOneDeviceShareOneCompile() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let first = try #require(ListRenderer(fonts: ListFontRegistry(), scale: 2, device: device))
        let compiled = ListPipeline.compiles
        let second = try #require(ListRenderer(fonts: ListFontRegistry(), scale: 3, device: device))
        #expect(ListPipeline.compiles == compiled)
        #expect(first.pipeline === second.pipeline)
    }

    @Test func aPrewarmLeavesTheRendererNothingToCompile() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        ListPipeline.prewarm()
        // The prewarm compiles for the system device; asking for it waits on that compile, if still running.
        let warmed = try ListPipeline.state(for: device)
        let compiled = ListPipeline.compiles
        let renderer = try #require(ListRenderer(fonts: ListFontRegistry(), scale: 2, device: device))
        #expect(ListPipeline.compiles == compiled)
        #expect(renderer.pipeline === warmed)
    }
}
