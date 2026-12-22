@testable import CmuxMetalList
import CmuxMetalListCore
import Foundation
import Metal
import Testing

/// Each renderer compiled the shaders from source in its init, on the main thread, before the first frame (the
/// iPhone list's open waited on it). The pipeline is compiled once per device for every list given one cache
/// (the host's, made at launch), and a prewarm does it off the main thread.
@Suite struct ListPipelineCacheTests {
    @Test @MainActor func twoListsGivenOneCacheCompileOnce() throws {
        let cache = ListPipelineCache()
        let first = try #require(ListSurface(presenter: ListFixturePresenter(), motion: .none, scale: 2, pipelines: cache))
        let second = try #require(ListSurface(presenter: ListFixturePresenter(), motion: .none, scale: 3, pipelines: cache))
        #expect(cache.compiles == 1)
        #expect(first.renderer.pipeline === second.renderer.pipeline)
    }

    @Test func aPrewarmLeavesTheRendererNothingToCompile() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let cache = ListPipelineCache()
        cache.prewarm()
        // The prewarm compiles for the system device; asking for it waits on that compile, if still running.
        let warmed = try cache.state(for: device)
        let renderer = try #require(ListRenderer(fonts: ListFontRegistry(), scale: 2, pipelines: cache, device: device))
        #expect(cache.compiles == 1)
        #expect(renderer.pipeline === warmed)
    }

    @Test func listsWithoutACacheEachCompileTheirOwn() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let one = ListPipelineCache(), two = ListPipelineCache()
        _ = try #require(ListRenderer(fonts: ListFontRegistry(), scale: 2, pipelines: one, device: device))
        _ = try #require(ListRenderer(fonts: ListFontRegistry(), scale: 2, pipelines: two, device: device))
        #expect(one.compiles == 1)
        #expect(two.compiles == 1)
    }
}
