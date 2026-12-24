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

    /// The prewarm also makes the continuous corner field: the first frame drawing such a corner made it on the main
    /// thread, about 70 ms of the phone list's first frame (c761c8b7's open).
    @Test func aPrewarmMakesTheCornerFieldOffTheMainThread() async throws {
        let cache = ListPipelineCache()
        #expect(!cache.cornersWarmed)
        cache.prewarm()
        let deadline = Date().addingTimeInterval(20)
        while !cache.cornersWarmed, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(cache.cornersWarmed, "the prewarm made the corner field")
        #expect(ListContinuousCorner.field.count == ListContinuousCorner.side * ListContinuousCorner.side * ListContinuousCorner.slices)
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
