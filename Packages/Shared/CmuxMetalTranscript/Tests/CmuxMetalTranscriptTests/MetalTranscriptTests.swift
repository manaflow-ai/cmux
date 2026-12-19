import CmuxMetalTranscriptCore
import CryptoKit
import Foundation
import Testing

@Suite("Metal transcript")
struct MetalTranscriptTests {
    /// The Swift fixtures are the Python script's, byte for byte (old views load the script's output, the Metal
    /// view builds them in process: both must draw the same transcript).
    @Test func fixturesMatchThePythonGenerator() throws {
        let url = try #require(Bundle.module.url(forResource: "expected-sha256", withExtension: "json"))
        let expected = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))
        for (key, sha) in expected.sorted(by: { $0.key < $1.key }) {
            let parts = key.split(separator: "@")
            let size = parts.count > 1 ? Int(parts[1]) : nil
            let set = try #require(TranscriptFixtures.Set(name: String(parts[0]), size: size))
            let bytes = TranscriptFixtures.jsonLines(TranscriptFixtures.items(set))
            let digest = SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()
            #expect(digest == sha, "\(key)")
        }
    }

    @Test func heightIndexAgreesWithALinearScan() {
        var heights: [Double] = []
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<1000 { heights.append(Double(Int.random(in: 0...80, using: &rng))) }
        var index = HeightIndex(heights: heights)
        var appended = HeightIndex()
        for h in heights { appended.append(h) }
        for _ in 0..<200 {
            let i = Int.random(in: 0..<heights.count, using: &rng)
            let h = Double(Int.random(in: 1...120, using: &rng))
            heights[i] = h
            index.set(i, h)
            appended.set(i, h)
        }
        var top = 0.0
        for i in heights.indices {
            #expect(index.top(i) == top)
            #expect(appended.top(i) == top)
            if heights[i] > 0 {
                let probe = top + heights[i] / 2
                #expect(index.block(at: probe).index == i)
            }
            top += heights[i]
        }
        #expect(index.total == top)
        index.removeLast(10)
        #expect(index.total == heights.dropLast(10).reduce(0, +))
    }

    /// Streaming an answer in small chunks leaves the same blocks as scanning the whole answer at once.
    @Test func streamedTailMatchesAFullScan() {
        let answer = TranscriptFixtures.items(.stream(bytes: 60_000))[0].text
        let full = TranscriptDocument(metrics: .mac)
        full.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, text: answer)])

        let streamed = TranscriptDocument(metrics: .mac)
        streamed.setItems([TranscriptItem(id: "a", role: .assistant, kind: .text, text: [])])
        var cursor = 0
        var step = 1
        while cursor < answer.count {
            let end = min(answer.count, cursor + step)
            streamed.appendText(Array(answer[cursor..<end]))
            cursor = end
            step = step % 97 + 7
        }
        #expect(streamed.blockCount == full.blockCount)
        for i in 0..<min(streamed.blockCount, full.blockCount) {
            let a = streamed.blocks[i], b = full.blocks[i]
            #expect(a.kind == b.kind && a.start == b.start && a.end == b.end && a.flags == b.flags && a.meta == b.meta,
                    "block \(i)")
        }
    }

    /// A reader scrolled up keeps their place while blocks above them are laid out (estimates turn exact).
    @Test func readerKeepsTheirPlaceWhileBlocksAboveLayOut() {
        let document = TranscriptDocument(metrics: .mac, width: 700)
        document.setItems(TranscriptFixtures.items(.mixed(count: 400)))
        let viewport = TranscriptViewport(document: document)
        viewport.setHeight(800)
        viewport.setOffset(document.totalHeight / 2, byReader: true)
        _ = viewport.frame()
        let anchor = viewport.anchorBlock
        let screenY = document.top(of: anchor) - viewport.offset
        // Lay out everything above, as the background would.
        for i in stride(from: anchor - 1, through: 0, by: -1) {
            let (_, delta) = document.laidBlock(i)
            viewport.applyHeightChange(block: i, delta: delta, anchor: anchor)
        }
        #expect(abs((document.top(of: anchor) - viewport.offset) - screenY) < 0.5)
    }
}
