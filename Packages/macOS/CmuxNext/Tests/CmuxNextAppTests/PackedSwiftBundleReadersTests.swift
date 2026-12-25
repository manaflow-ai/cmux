import Foundation
import Testing
@testable import CmuxNextAgentActivity
@testable import CmuxNextBrowserImport
@testable import CmuxNextServer

@Suite struct PackedSwiftBundleReadersTests {
    private static func makeBundle(files: [(String, Data)]) throws -> (URL, Bundle) {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "cmux-packed-app-res-\(UUID().uuidString).bundle", directoryHint: .isDirectory)
        let resources = root.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.cmuxterm.test.packed-app</string>
            <key>CFBundlePackageType</key><string>BNDL</string>
        </dict></plist>
        """
        try Data(plist.utf8).write(to: root.appending(path: "Contents/Info.plist"))
        for (rel, data) in files {
            let dest = resources.appending(path: rel)
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: dest)
        }
        let bundle = try #require(Bundle(url: root))
        return (root, bundle)
    }

    private static func deflateRaw(_ raw: Data) throws -> Data {
        try (raw as NSData).compressed(using: .zlib) as Data
    }

    @Test func agentActivityResolvesLogicalIndexAndInflatesPackedHTML() throws {
        let html = "<!doctype html><html><body>agent-activity</body></html>"
        let (root, bundle) = try Self.makeBundle(files: [
            ("agent-activity/index.html.deflate", try Self.deflateRaw(Data(html.utf8))),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let page = try #require(AgentActivityHostView.bundledPage(in: bundle))
        #expect(page.lastPathComponent == "index.html")
        #expect(page.deletingLastPathComponent().lastPathComponent == "agent-activity")
        #expect(AgentActivityHostView.loadBundledHTML(at: page) == html)
    }

    @Test func browserSourceRegistryAndPairingWordsReadPackedDeflate() throws {
        let sources = Data(#"{"schemaVersion":1,"engines":{},"browsers":[]}"#.utf8)
        let words = (0..<2048).map { String(format: "word%04d", $0) }.joined(separator: "\n") + "\n"
        let (root, bundle) = try Self.makeBundle(files: [
            ("browser-sources.json.deflate", try Self.deflateRaw(sources)),
            ("pairing-words.txt.deflate", try Self.deflateRaw(Data(words.utf8))),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let registry = try #require(BrowserSourceRegistry.loadBundled(in: bundle))
        #expect(registry.schemaVersion == 1)
        #expect(registry.browsers.isEmpty)

        let loadedWords = PairingWords.load(in: bundle)
        #expect(loadedWords.count == 2048)
        #expect(loadedWords.first == "word0000")
        #expect(loadedWords.last == "word2047")
    }
}
