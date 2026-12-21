import CmuxMobileArtifacts
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

/// The pure half of a Mac file's page (`MacFileScheme`): addresses, ranges, types, charsets, the
/// `file:` rewrite and the `localhost` ports a page names.
@Suite struct MacFileSchemeTests {
    typealias Scheme = MacFileScheme

    // MARK: Addresses

    @Test(arguments: [
        "file:///Users/me/reports/index.html",
        "file:///Users/me/reports/a%20b/caf%C3%A9%20%C3%BC.html",
        "file:///Users/me/r/index.html?tab=2#figure-3",
        "file:///Users/me/100%25/x.html",
    ])
    func aFileAddressRoundTrips(_ address: String) throws {
        let file = try #require(URL(string: address))
        let page = try #require(Scheme.pageURL(for: file))
        #expect(page.scheme == "cmux-mac-file")
        #expect(page.host() == "mac")
        #expect(Scheme.fileURL(for: page)?.absoluteString == address)
    }

    @Test func pathsAreDecodedOnceWithoutQueryOrFragment() throws {
        let page = try #require(URL(string: "cmux-mac-file://mac/Users/me/a%20b/caf%C3%A9.png?v=3#x"))
        #expect(Scheme.path(of: page) == "/Users/me/a b/café.png")
        // A file whose name has a literal `%20` is written `%2520` in the page.
        let literal = try #require(URL(string: "cmux-mac-file://mac/Users/me/a%2520b.png"))
        #expect(Scheme.path(of: literal) == "/Users/me/a%20b.png")
    }

    @Test func relativeReferencesResolveBesideTheFile() throws {
        let page = try #require(Scheme.pageURL(for: URL(filePath: "/Users/me/reports/run 1/index.html")))
        func resolve(_ ref: String) -> String? { URL(string: ref, relativeTo: page).flatMap { Scheme.path(of: $0.absoluteURL) } }
        #expect(resolve("shot.png") == "/Users/me/reports/run 1/shot.png")
        #expect(resolve("media/clip.mp4") == "/Users/me/reports/run 1/media/clip.mp4")
        #expect(resolve("../shared/style.css") == "/Users/me/reports/shared/style.css")
        #expect(resolve("/Users/me/other/data.json") == "/Users/me/other/data.json")
        #expect(resolve("a%20b.png?x=1#y") == "/Users/me/reports/run 1/a b.png")
    }

    @Test func onlyFileAddressesMap() throws {
        #expect(Scheme.pageURL(for: try #require(URL(string: "https://example.com/a.html"))) == nil)
        #expect(Scheme.fileURL(for: try #require(URL(string: "https://mac/a.html"))) == nil)
    }

    // MARK: Ranges

    @Test func rangesParseAsServersRead() {
        #expect(Scheme.ByteRange(header: "bytes=0-1") == .from(0, through: 1))
        #expect(Scheme.ByteRange(header: "bytes=100-") == .from(100, through: nil))
        #expect(Scheme.ByteRange(header: "bytes=-500") == .suffix(500))
        #expect(Scheme.ByteRange(header: "bytes=5-9, 20-30") == .from(5, through: 9))
        #expect(Scheme.ByteRange(header: nil) == nil)
        #expect(Scheme.ByteRange(header: "bytes=9-5") == nil)
        #expect(Scheme.ByteRange(header: "items=0-1") == nil)
    }

    @Test func rangesResolveInsideTheFileAndUnderTheCap() {
        let cap: Int64 = 4 << 20
        #expect(Scheme.ByteRange.from(0, through: 1).resolve(size: 10_000_000, cap: cap)! == (0, 2))
        // An open-ended read of a long movie: one cap's worth, the player asks for the rest.
        #expect(Scheme.ByteRange.from(0, through: nil).resolve(size: 10_000_000, cap: cap)! == (0, cap))
        #expect(Scheme.ByteRange.from(9_999_000, through: nil).resolve(size: 10_000_000, cap: cap)! == (9_999_000, 1000))
        #expect(Scheme.ByteRange.from(5, through: 999).resolve(size: 100, cap: cap)! == (5, 95))
        #expect(Scheme.ByteRange.suffix(10).resolve(size: 100, cap: cap)! == (90, 10))
        // Past the end: 416.
        #expect(Scheme.ByteRange.from(100, through: nil).resolve(size: 100, cap: cap) == nil)
    }

    // MARK: Types and charsets

    @Test(arguments: [
        ("a/index.html", "text/html"), ("x.mjs", "text/javascript"), ("x.js", "text/javascript"), ("s.css", "text/css"),
        ("d.json", "application/json"), ("f.woff2", "font/woff2"), ("c.mp4", "video/mp4"), ("c.MOV", "video/quicktime"),
        ("c.m4v", "video/mp4"), ("a.m4a", "audio/mp4"), ("i.svg", "image/svg+xml"), ("i.avif", "image/avif"),
        ("i.webp", "image/webp"), ("w.wasm", "application/wasm"), ("doc.pdf", "application/pdf"), ("noext", "application/octet-stream"),
    ])
    func typesByExtension(_ path: String, _ mime: String) {
        #expect(Scheme.mimeType(forPath: "/Users/me/" + path) == mime)
    }

    @Test func utf8TextWithoutADeclarationSaysUTF8() {
        let html = Data("<html><body>caf\u{e9} \u{1F600}</body></html>".utf8)
        #expect(Scheme.contentType("text/html", head: html) == "text/html; charset=utf-8")
        // Cut inside a character (a first chunk): still UTF-8.
        #expect(Scheme.contentType("text/html", head: html.prefix(html.count - 9)) == "text/html; charset=utf-8")
    }

    @Test func aDeclaredCharsetIsTheFilesOwn() {
        let latin1 = Data("<meta charset=\"iso-8859-1\"><p>caf".utf8) + Data([0xE9])
        #expect(Scheme.contentType("text/html", head: latin1) == "text/html")
        #expect(Scheme.contentType("text/css", head: Data("@charset \"utf-16\";".utf8)) == "text/css")
        #expect(Scheme.contentType("text/html", head: Data([0xEF, 0xBB, 0xBF]) + Data("<p>x".utf8)) == "text/html")
        // Not UTF-8 and nothing declared: WebKit guesses, as for a `file:` page on the Mac.
        #expect(Scheme.contentType("text/html", head: Data([0x3C, 0x70, 0x3E, 0xE9, 0xE8, 0x20])) == "text/html")
        #expect(Scheme.contentType("image/png", head: Data([0x89, 0x50])) == "image/png")
    }

    // MARK: The `file:` rewrite

    func rewrite(_ text: String, chunk: Int) -> String {
        var rewriter = MacFileAddressRewriter()
        let bytes = Array(text.utf8)
        var out = Data()
        var index = 0
        while index < bytes.count {
            out += rewriter.feed(Data(bytes[index..<min(bytes.count, index + chunk)]))
            index += chunk
        }
        out += rewriter.finish()
        return String(decoding: out, as: UTF8.self)
    }

    @Test(arguments: [1, 2, 3, 7, 16, 4096])
    func fileAddressesTheMarkupLoadsBecomePageAddresses(_ chunk: Int) {
        let html = """
        <img src="file:///Users/me/a.png"><img src='FILE:///Users/me/b.png'>
        <img srcset="file:///Users/me/s1.png 1x, file:///Users/me/s2.png 2x">
        <div style="background:url(file:///Users/me/bg.jpg)"></div><video poster=file://localhost/Users/me/p.jpg>
        <script>fetch(`file:///Users/me/d.json`); const p = 'file://' + '/Users/me/e.json';</script>
        <p>Open file:///Users/me/report.html on the Mac.</p><code>file:///x</code>
        """
        let out = rewrite(html, chunk: chunk)
        #expect(out.contains(#"src="cmux-mac-file://mac/Users/me/a.png""#))
        #expect(out.contains(#"src='cmux-mac-file://mac/Users/me/b.png'"#))
        #expect(out.contains("cmux-mac-file://mac/Users/me/s1.png 1x, cmux-mac-file://mac/Users/me/s2.png 2x"))
        #expect(out.contains("url(cmux-mac-file://mac/Users/me/bg.jpg)"))
        #expect(out.contains("poster=cmux-mac-file://mac/Users/me/p.jpg"))
        #expect(out.contains("fetch(`cmux-mac-file://mac/Users/me/d.json`)"))
        #expect(out.contains("'cmux-mac-file://mac' + '/Users/me/e.json'"))
        // Prose keeps what the person reads on the Mac.
        #expect(out.contains("<p>Open file:///Users/me/report.html on the Mac.</p><code>file:///x</code>"))
    }

    @Test func textWithoutFileAddressesIsUntouched() {
        let text = "fine filters; files=3; profile: 'f' f"
        #expect(rewrite(text, chunk: 3) == text)
    }

    // MARK: localhost

    @Test func theLocalhostPortsAPageNames() {
        let html = Data(#"<img src="http://localhost:8000/a.png"><script src="http://127.0.0.1:5173/@vite/client"></script> https://example.com:8443/ HTTP://LOCALHOST:3000/x [::1]"#.utf8)
        #expect(Scheme.loopbackPorts(in: html) == [8000, 5173, 3000])
    }

    // MARK: Refusals

    @Test func refusalsAreTheStatusesAWebServerWouldGive() {
        #expect(MacFileRefusal(code: "not_found", message: "").httpStatus == 404)
        #expect(MacFileRefusal(code: "privacy", message: "").httpStatus == 403)
        #expect(MacFileRefusal(code: "forbidden", message: "").httpStatus == 403)
        #expect(MacFileRefusal(code: MacFileRefusal.noLink, message: "").httpStatus == 504)
        #expect(MacFileRefusal(code: MacFileRefusal.stalled, message: "").isTransient)
        #expect(!MacFileRefusal(code: "privacy", message: "").isTransient)
    }

    // MARK: Links

    /// A symlink reads as the file it names, all of it: its own attributes are the link's few bytes,
    /// and a picture cut to them did not show (corpus `symlink/`, 2026-12-21).
    @Test func aSymlinkReadsAsTheFileItNames() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "mac-link-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root.appending(path: "img"), withIntermediateDirectories: true)
        let bytes = Data((0 ..< 5000).map { UInt8($0 % 251) })
        try bytes.write(to: root.appending(path: "img/red.png"))
        try FileManager.default.createSymbolicLink(atPath: root.appending(path: "link.png").path, withDestinationPath: "img/red.png")
        try FileManager.default.createSymbolicLink(atPath: root.appending(path: "dir").path, withDestinationPath: "img")
        let reader = DirectoryMacFileReader(root: root, chunk: 1024)
        for path in ["/link.png", "/dir/red.png"] {
            let body = try await reader.open(path: path, macID: nil, offset: 0, length: nil, modified: nil)
            var read = Data()
            while let chunk = try await body.next() { read.append(chunk) }
            await body.cancel()
            #expect(body.size == 5000, "\(path)")
            #expect(read == bytes, "\(path)")
        }
    }

    /// Bytes cut inside a character are still UTF-8; bytes no UTF-8 text has are not, wherever they are.
    @Test func onlyARealCutCountsAsUTF8() {
        #expect(Scheme.isUTF8Prefix(Data("caf\u{e9}".utf8).dropLast()))
        #expect(Scheme.isUTF8Prefix(Data("\u{1F600}".utf8).dropLast(2)))
        #expect(!Scheme.isUTF8Prefix(Data([0x3C, 0x70, 0x3E, 0xE9, 0xE8, 0x20])))
        #expect(Scheme.isUTF8Prefix(Data([0x3C, 0x70, 0x3E, 0xE9])))
        #expect(!Scheme.isUTF8Prefix(Data([0x61, 0xFF])))
    }
}
