#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
import WebKit
@testable import CmuxMobileWorkspaces

/// Every page of the local-file corpus (`Fixtures/LocalFiles`, made by
/// `cmux-next-ios/verify/local-files/make_fixtures.py` from the shapes real agent reports take):
/// relative, `../`, subfolder, root-absolute and `file://` addresses, srcset and picture, video and
/// audio (Range reads, a seek, a `.mov`), CSS `url()`/`@import`/fonts, modules, fetch and XHR,
/// lazy pictures, queries and fragments, odd names, symlinks, a Latin-1 page, an iframe, a missing
/// file, and a page over 24 MiB made here.
///
/// Each page is measured both ways and printed as one `LOCALFILES-CORPUS` line (the report reads
/// them): `before` as the phone showed it until now (the file's text, `loadHTMLString(_, baseURL:
/// nil)`, refused over 24 MiB or not UTF-8) and `after` through `MacFileSchemeHandler`. Only `after`
/// is held to the corpus's numbers.
@MainActor
@Suite(.serialized) struct MacFilePageCorpusTests {
    struct Index: Decodable {
        struct Page: Decodable {
            var path: String
            var category: String
            var expected: Int
            var media: Int
            var images: Int
            var checksExpected: Int
            var checks: [String]
            var failures: [String]?
            var optional: Bool?
        }
        var pages: [Page]
    }

    /// A writable copy of the corpus with `__ROOT__` filled in, and the page over 24 MiB written.
    static func corpus() throws -> (root: URL, index: Index) {
        let bundled = try #require(Bundle.module.url(forResource: "LocalFiles", withExtension: nil))
        let root = FileManager.default.temporaryDirectory.appending(path: "local-files-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: bundled, to: root)
        let path = root.path(percentEncoded: false).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        while let file = enumerator?.nextObject() as? URL {
            guard ["html", "css", "mjs", "js"].contains(file.pathExtension),
                  let text = try? String(contentsOf: file, encoding: .utf8), text.contains("__ROOT__") else { continue }
            try text.replacingOccurrences(of: "__ROOT__", with: "/" + path).write(to: file, atomically: true, encoding: .utf8)
        }
        // 25 MiB on the wire, a small DOM: the padding is a comment. Millions of elements made the
        // page's WebContent process 9 GB and its scroll walk endless, which proves nothing about streaming.
        var huge = Data("<!doctype html><html><head><title>huge</title></head><body><p>huge</p><!--".utf8)
        let line = Data(String(repeating: "padding ", count: 4096).utf8)
        while huge.count < 25 << 20 { huge.append(line) }
        huge.append(Data(#"--><img src="../assets/img/red.png"></body></html>"#.utf8))
        try FileManager.default.createDirectory(at: root.appending(path: "huge"), withIntermediateDirectories: true)
        try huge.write(to: root.appending(path: "huge/index.html"))
        var index = try JSONDecoder().decode(Index.self, from: Data(contentsOf: root.appending(path: "index.json")))
        index.pages.append(.init(path: "huge/index.html", category: "over-24MiB", expected: 1, media: 0, images: 1,
                                 checksExpected: 0, checks: []))
        return (root, index)
    }

    struct Result: Encodable {
        var page: String
        var category: String
        var before: Side
        var after: Side
        struct Side: Encodable {
            var opened: Bool
            var images: Int
            var imagesOK: Int
            var media: Int
            var mediaOK: Int
            var checks: Int
            var checksExpected: Int
            var files: Int
            var filesExpected: Int
        }
    }

    func until(seconds: Double = 20, _ check: () -> Bool) async {
        let end = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while !check(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// The phone until now: the file's text with no address.
    func before(_ file: URL, _ page: Index.Page) async throws -> Result.Side {
        let data = try Data(contentsOf: file)
        guard data.count <= 24 << 20, let html = String(data: data, encoding: .utf8) else {
            return .init(opened: false, images: page.images, imagesOK: 0, media: page.media, mediaOK: 0, checks: 0,
                         checksExpected: page.checksExpected, files: 0, filesExpected: page.expected)
        }
        let web = WKWebView(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        MacFilePageTests.show(web)
        web.loadHTMLString(html, baseURL: nil)
        await until { !web.isLoading && web.url != nil }
        let loaded = try await MacFilePageTests.loaded(web)
        // With no address nothing beside the file can be asked for: only `data:`/`blob:` load.
        return .init(opened: true, images: loaded.images, imagesOK: loaded.imagesOK, media: loaded.media, mediaOK: loaded.mediaOK,
                     checks: loaded.checks.count, checksExpected: page.checksExpected, files: 0, filesExpected: page.expected)
    }

    func after(_ file: URL, _ page: Index.Page) async throws -> (Result.Side, Set<String>) {
        let reader = CountingReader(base: DirectoryMacFileReader(root: URL(filePath: "/")), delay: .zero)
        let model = BrowserTabModel(url: nil, guardsMacAddresses: true, macFiles: (reader: reader, macID: nil))
        MacFilePageTests.show(model.webView)
        model.load(file)
        await until(seconds: 60) { model.problem != nil || (!model.isLoading && model.webView.url != nil) }
        guard model.problem == nil else {
            return (.init(opened: false, images: page.images, imagesOK: 0, media: page.media, mediaOK: 0, checks: 0,
                          checksExpected: page.checksExpected, files: 0, filesExpected: page.expected), [])
        }
        let loaded = try await MacFilePageTests.loaded(model.webView)
        // Distinct files read, the page's own document aside.
        let files = Set(reader.paths).subtracting([file.path(percentEncoded: false)])
        return (.init(opened: true, images: loaded.images, imagesOK: loaded.imagesOK, media: loaded.media, mediaOK: loaded.mediaOK,
                      checks: loaded.checks.count, checksExpected: page.checksExpected, files: files.count, filesExpected: page.expected),
                files)
    }

    @Test(.timeLimit(.minutes(30))) func everyCorpusPageLoadsWhole() async throws {
        let (root, index) = try Self.corpus()
        #expect(index.pages.count >= 21)
        var results: [Result] = []
        for page in index.pages {
            let file = URL(filePath: root.appending(path: page.path).path(percentEncoded: false))
            let was = try await before(file, page)
            let (now, files) = try await after(file, page)
            results.append(Result(page: page.path, category: page.category, before: was, after: now))
            let line = try String(decoding: JSONEncoder().encode(results.last), as: UTF8.self)
            print("LOCALFILES-CORPUS \(line)")
            if page.optional == true { continue }
            #expect(now.opened, "\(page.path) opens")
            // `images` counts the pictures that load: a page's `failures` are already left out.
            #expect(now.imagesOK == page.images, "\(page.path): pictures \(now.imagesOK)/\(page.images)")
            #expect(now.mediaOK == page.media, "\(page.path): media \(now.mediaOK)/\(page.media)")
            #expect(now.checks >= page.checksExpected, "\(page.path): script checks \(now.checks)/\(page.checksExpected)")
            #expect(files.count == page.expected, "\(page.path): files read \(files.sorted())")
        }
        let opened = results.filter(\.after.opened).count
        let wasOpened = results.filter(\.before.opened).count
        print("LOCALFILES-CORPUS-SUMMARY pages=\(results.count) opened_before=\(wasOpened) opened_after=\(opened)")
    }
}
#endif
