import Foundation
@testable import MessagesLabHome
import Testing

@Suite struct SpringsResourceLoaderTests {
    private func makeBundle(files: [String: Data]) throws -> (URL, Bundle) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("springs-loader-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, data) in files {
            try data.write(to: dir.appendingPathComponent(name))
        }
        let bundle = try #require(Bundle(url: dir))
        return (dir, bundle)
    }

    @Test func loadsDeflatedSpringsJSONAndMatchesRaw() throws {
        let raw = Data(#"{"transcript.send":{"from":0,"to":1,"components":[{"duration":0.35,"bounce":0.1}]}}"#.utf8)
        let deflated = try (raw as NSData).compressed(using: .zlib) as Data
        let (dir, bundle) = try makeBundle(files: ["springs.json.deflate": deflated])
        defer { try? FileManager.default.removeItem(at: dir) }

        let loaded = try #require(SpringsResourceLoader(bundles: [bundle]).loadJSON())
        let entry = try #require(loaded["transcript.send"])
        #expect(entry["to"] as? Int == 1)
    }

    @Test func corruptDeflateFallsThroughToNextCandidateBundle() throws {
        let raw = Data(#"{"transcript.send":{"from":0,"to":2,"components":[]}}"#.utf8)
        let (badDir, badBundle) = try makeBundle(files: ["springs.json.deflate": Data([0xFF, 0x00, 0xAB])])
        let (goodDir, goodBundle) = try makeBundle(files: ["springs.json": raw])
        defer {
            try? FileManager.default.removeItem(at: badDir)
            try? FileManager.default.removeItem(at: goodDir)
        }

        let loaded = try #require(SpringsResourceLoader(bundles: [badBundle, goodBundle]).loadJSON())
        let entry = try #require(loaded["transcript.send"])
        #expect(entry["to"] as? Int == 2)
    }
}
