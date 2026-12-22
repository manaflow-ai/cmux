@testable import CmuxMetalList
import CmuxMetalListCore
import Foundation
import Metal
import QuartzCore
import Testing

/// A drawn frame says where its main-thread time went (`ListFrameStats.lastSteps`): the iPhone list's first animated
/// frame after a fold took 4-6 ms of `lastCpuMs` (2026-12-22), and the total alone could not tell layout, glyphs and
/// waits apart.
@Suite struct ListFrameStepsTests {
    @MainActor @Test func aDrawnFrameSplitsItsTimeIntoSteps() throws {
        let surface = try #require(ListSurface(presenter: ListFixturePresenter(), motion: .none, scale: 2))
        surface.engine.backgroundLayout = false
        surface.engine.setViewport(width: 240, height: 200, scale: 2)
        surface.engine.apply(ListFixture.make(count: 50).snapshot(), animated: false)
        let layer = CAMetalLayer()
        layer.device = surface.renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: 480, height: 400)
        #expect(surface.drawIfNeeded(layer: layer, now: 1))
        let stats = surface.stats, steps = stats.lastSteps
        let named = steps.named
        #expect(named.map(\.0) == ["layout", "build", "gpuWait", "drawableWait", "encode"])
        #expect(named.allSatisfy { $0.1 >= 0 })
        #expect(steps.layout > 0 && steps.build > 0, "the engine laid the rows out and the renderer built their quads")
        let sum = named.reduce(0) { $0 + $1.1 }
        // The steps tile the frame from its start to its encode (to rounding).
        #expect(abs(sum - stats.lastCpuMs) < 0.01, "steps \(sum) ms vs frame \(stats.lastCpuMs) ms")
    }

    @Test func recordFrameKeepsTheLastSteps() {
        let stats = ListFrameStats()
        let steps = ListFrameSteps(layout: 1, build: 2, gpuWait: 0.5, drawableWait: 0.25, encode: 0.25)
        stats.recordFrame(started: 0, cpuMs: 4, frame: ListFrame(), quads: 10, steps: steps)
        #expect(stats.lastSteps == steps)
        #expect(stats.lastCpuMs == 4)
    }
}
