import CmuxHomeRender
@testable import CmuxNextHome
import CoreGraphics
import Foundation
import Testing

@Suite struct OndineMermaidRendererEvictionTests {
    private nonisolated static let fakeScript = Data("""
    globalThis.ondine = {
      wasm: {},
      create: function () {
        return {
          render: function () {
            return {
              svg: '<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20" viewBox="0 0 40 20"><rect width="40" height="20" fill="#888888"/></svg>',
              width: 40,
              height: 20
            };
          }
        };
      }
    };
    """.utf8)

    @Test func boundedFIFOEvictionRetainsRecentRendersAndImages() throws {
        let fakeScript = Self.fakeScript
        let renderer = OndineMermaidRenderer(
            script: URL(fileURLWithPath: "/tmp/fake-ondine.min.js"),
            maxRenders: 2,
            maxImages: 2,
            readData: { _ in fakeScript }
        )

        #expect(renderer.layout(mermaid: "graph TD\nA-->B", maxWidth: 300) == CGSize(width: 40, height: 20))
        #expect(renderer.layout(mermaid: "graph TD\nB-->C", maxWidth: 300) == CGSize(width: 40, height: 20))
        #expect(renderer.renderCacheCount == 2)
        #expect(renderer.renderRunCount == 2)

        // Adding a 3rd diagram evicts only the oldest ("A-->B"), keeping "B-->C" cached.
        #expect(renderer.layout(mermaid: "graph TD\nC-->D", maxWidth: 300) == CGSize(width: 40, height: 20))
        #expect(renderer.renderCacheCount == 2)
        #expect(renderer.renderRunCount == 3)

        _ = renderer.layout(mermaid: "graph TD\nB-->C", maxWidth: 300)
        #expect(renderer.renderRunCount == 3)

        _ = renderer.layout(mermaid: "graph TD\nA-->B", maxWidth: 300)
        #expect(renderer.renderRunCount == 4)

        // Same bounded FIFO eviction applies to rasterized CGImage cache.
        let styleA = HomeDiagramStyle(background: .rgb255(59, 59, 61), foreground: .gray255(225), accent: .rgb255(69, 140, 255))
        let styleB = HomeDiagramStyle(background: .rgb255(250, 250, 252), foreground: .gray255(20), accent: .rgb255(10, 120, 250))
        let styleC = HomeDiagramStyle(background: .rgb255(30, 30, 34), foreground: .gray255(240), accent: .rgb255(80, 200, 120))

        _ = try #require(renderer.image(mermaid: "graph TD\nA-->B", maxWidth: 300, style: styleA, scale: 2))
        _ = try #require(renderer.image(mermaid: "graph TD\nA-->B", maxWidth: 300, style: styleB, scale: 2))
        #expect(renderer.imageCacheCount == 2)
        #expect(renderer.imageRasterCount == 2)

        _ = try #require(renderer.image(mermaid: "graph TD\nA-->B", maxWidth: 300, style: styleC, scale: 2))
        #expect(renderer.imageCacheCount == 2)
        #expect(renderer.imageRasterCount == 3)

        _ = try #require(renderer.image(mermaid: "graph TD\nA-->B", maxWidth: 300, style: styleB, scale: 2))
        #expect(renderer.imageRasterCount == 3)

        _ = try #require(renderer.image(mermaid: "graph TD\nA-->B", maxWidth: 300, style: styleA, scale: 2))
        #expect(renderer.imageRasterCount == 4)
    }
}
