import Foundation
import Testing
@testable import CmuxNextBrowser
@testable import CmuxNextIcons

@Suite struct PackedBundleResourceTests {
    private static func makeBundle(files: [(String, Data)]) throws -> (URL, Bundle) {
        let root = FileManager.default.temporaryDirectory
            .appending(path: "cmux-packed-res-\(UUID().uuidString).bundle", directoryHint: .isDirectory)
        let resources = root.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
            <key>CFBundleIdentifier</key><string>com.cmuxterm.test.packed</string>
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

    @Test func iconResourcesReadsPackedDeflateAndRejectsCorrupt() throws {
        let json = Data(#"{"id":"cmux","version":1,"grid":24,"icons":{}}"#.utf8)
        let (root, bundle) = try Self.makeBundle(files: [
            ("cmux-icons.json.deflate", try Self.deflateRaw(json)),
            ("broken.json.deflate", Data([0xFF, 0xFF, 0xFF, 0xFF])),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        #expect(IconResources.json(named: "cmux-icons", in: bundle) == json)
        #expect(IconResources.json(named: "broken", in: bundle) == nil)
        #expect(IconResources.json(named: "missing", in: bundle) == nil)
    }

    @Test func browserDesignModeScriptInflatesPackedDeflate() throws {
        let script = Data("globalThis.__cmuxDesignMode = { enable() {} };\n".utf8)
        let (root, bundle) = try Self.makeBundle(files: [
            ("BrowserDesignModeRuntime.js.deflate", try Self.deflateRaw(script)),
            ("corrupt.js.deflate", Data([0xFF, 0xFF, 0xFF, 0xFF])),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let reader = PackedBundleResource(bundle: bundle)
        let url = reader.url(forResource: "BrowserDesignModeRuntime", withExtension: "js")
        let design = BrowserDesignModeScript(resourceURL: url, reader: reader)
        #expect(try design.runtime() == String(decoding: script, as: UTF8.self))

        let badURL = reader.url(forResource: "corrupt", withExtension: "js")
        let badDesign = BrowserDesignModeScript(resourceURL: badURL, reader: reader)
        #expect(throws: (any Error).self) { _ = try badDesign.runtime() }
    }

    @Test func publicSuffixListAndTopLevelDomainsAndShimABIReadPackedDeflate() throws {
        let psl = Data("// comment\ncom\nco.uk\nuk\n".utf8)
        let tlds = Data("# IANA\nCOM\nORG\n".utf8)
        let header = Data("int cmux_shim_abi_probe(void);\n".utf8)
        let (root, bundle) = try Self.makeBundle(files: [
            ("PublicSuffixList.dat.deflate", try Self.deflateRaw(psl)),
            ("TopLevelDomains.txt.deflate", try Self.deflateRaw(tlds)),
            ("cmux_cef_shim.h.deflate", try Self.deflateRaw(header)),
        ])
        defer { try? FileManager.default.removeItem(at: root) }

        let list = try #require(PublicSuffixList.bundled(in: bundle))
        #expect(list.registrableDomain(of: "www.bbc.co.uk") == "bbc.co.uk")

        let loadedTLDs = TopLevelDomains.load(in: bundle)
        #expect(loadedTLDs == ["com", "org"])

        #expect(CEFShimABI.bundledIdentity(in: bundle) == CEFShimABI.identity(of: header))
    }
}
