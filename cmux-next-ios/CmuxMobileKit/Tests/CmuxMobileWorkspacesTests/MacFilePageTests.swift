#if os(iOS)
import CmuxMobileArtifacts
import Foundation
import Testing
import UIKit
import WebKit
@testable import CmuxMobileWorkspaces

/// A Mac file's page in the phone's own web view, through `MacFileSchemeHandler`, with the Mac's
/// files read from a folder here (`DirectoryMacFileReader`, root `/`: a Mac path is this path).
///
/// Before this, the page was the file's text loaded with no address (`loadHTMLString(_, baseURL:
/// nil)`): every picture, movie, style sheet and script beside it failed, a page over 24 MiB or
/// not UTF-8 did not open, and a tab restored before its link was up showed a card.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5))) struct MacFilePageTests {
    // MARK: Helpers

    /// A folder of the "Mac's" files for one test.
    static func folder(_ name: String = #function) throws -> URL {
        let slug = name.filter { $0.isLetter || $0.isNumber }
        let url = FileManager.default.temporaryDirectory.appending(path: "mac-files-\(slug)-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func png(_ color: UIColor, size: CGFloat = 8) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).pngData { context in
            color.setFill()
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        }
    }

    static func write(_ data: Data, _ path: String, in root: URL) throws {
        let url = root.appending(path: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    static func write(_ text: String, _ path: String, in root: URL) throws { try write(Data(text.utf8), path, in: root) }

    func page(_ reader: any MacFileReading) -> BrowserTabModel {
        let model = BrowserTabModel(url: nil, guardsMacAddresses: true, macFiles: (reader: reader, macID: nil))
        Self.show(model.webView)
        return model
    }

    /// Puts `web` on screen, as a tab is: WebKit starts no media (no `<video>` reads its file) in a
    /// page that is in no window.
    static func show(_ web: WKWebView) {
        let window = Self.window
        window.subviews.forEach { $0.removeFromSuperview() }
        web.frame = window.bounds
        window.addSubview(web)
    }

    static let window: UIWindow = {
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.isHidden = false
        return window
    }()

    func until(seconds: Double = 15, _ check: () -> Bool) async {
        let end = ContinuousClock.now.advanced(by: .milliseconds(Int(seconds * 1000)))
        while !check(), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// Loads `file` and waits for the page to finish (or show its card).
    func open(_ model: BrowserTabModel, _ file: URL) async {
        model.load(file)
        // Started first: before its navigation begins a page is not loading either, and a check
        // then read the tab's title as "" (2026-12-21).
        await until { model.problem != nil || model.webView.isLoading || model.webView.url != nil }
        // A loaded simulator host took 15-30 s for a page (2026-12-21).
        await until(seconds: 60) { model.problem != nil || (!model.isLoading && model.webView.url != nil) }
    }

    /// What the page loaded, read from the page: its pictures (scrolled through, so lazy ones
    /// load), its media's metadata, its style sheets and the checks its own scripts pushed.
    struct Loaded: Decodable, Equatable {
        var images: Int
        var imagesOK: Int
        var media: Int
        var mediaOK: Int
        var checks: [String]
        var checksExpected: Int
    }

    func loaded(_ model: BrowserTabModel) async throws -> Loaded { try await Self.loaded(model.webView) }

    static func loaded(_ web: WKWebView) async throws -> Loaded {
        let script = """
        const sleep = (ms) => new Promise(r => setTimeout(r, ms));
        for (let i = 0; i < 600 && document.readyState !== 'complete'; i++) await sleep(50);
        // At most 120 steps and 30 s: a tall page is walked in bigger steps. An off-screen web view
        // throttles its timers, so a walk of 400 px steps down a very tall page never ended (the
        // 25 MiB corpus page held a slot for 10 hours, 2026-12-21).
        const height = document.documentElement.scrollHeight, step = Math.max(400, Math.ceil(height / 120));
        const walkEnd = Date.now() + 30000;
        for (let y = 0; y <= height && Date.now() < walkEnd; y += step) { window.scrollTo(0, y); await sleep(30); }
        window.scrollTo(0, 0);
        const imgs = [...document.images];
        const done = (el, ok, bad) => new Promise(r => { el.addEventListener(ok, r, {once: true}); el.addEventListener(bad, r, {once: true}); setTimeout(r, 8000); });
        await Promise.all(imgs.map(i => i.complete ? 0 : done(i, 'load', 'error')));
        const media = [...document.querySelectorAll('video, audio')];
        await Promise.all(media.map(m => m.readyState >= 1 ? 0 : (m.preload = 'metadata', m.load(), done(m, 'loadedmetadata', 'error'))));
        for (let i = 0; i < 100 && (window.__checks || []).length < (window.__checksExpected || 0); i++) await sleep(50);
        return JSON.stringify({
          images: imgs.length, imagesOK: imgs.filter(i => i.naturalWidth > 0).length,
          media: media.length, mediaOK: media.filter(m => m.readyState >= 1).length,
          checks: (window.__checks || []).map(String), checksExpected: window.__checksExpected || 0,
        });
        """
        let json = try await web.callAsyncJavaScript(script, contentWorld: .page) as? String ?? "{}"
        return try JSONDecoder().decode(Loaded.self, from: Data(json.utf8))
    }

    func evaluate(_ model: BrowserTabModel, _ script: String) async throws -> String {
        try await model.webView.callAsyncJavaScript(script, contentWorld: .page) as? String ?? ""
    }

    // MARK: A report and everything beside it

    @Test func aReportLoadsEverythingBesideIt() async throws {
        let root = try Self.folder()
        try Self.write(Self.png(.red), "run 1/shot.png", in: root)
        try Self.write(Self.png(.green), "run 1/media/caf\u{e9} \u{fc}.png", in: root)
        try Self.write(Self.png(.blue), "shared/bg.png", in: root)
        try Self.write(Self.png(.orange), "abs/pic.png", in: root)
        try Self.write(Self.png(.purple), "run 1/lazy.png", in: root)
        try Self.write(".hero { background: url(bg.png); height: 8px }", "shared/style.css", in: root)
        try Self.write("@import url('style.css');", "shared/main.css", in: root)
        try Self.write(#"{"rows": 3}"#, "run 1/data/rows.json", in: root)
        try Self.write("export const answer = 42;", "run 1/js/lib.mjs", in: root)
        try Self.write("import { answer } from './lib.mjs'; window.__checks.push('module:' + answer);", "run 1/js/app.mjs", in: root)
        try Self.write("""
        <!doctype html><html><head><title>Run 1</title>
        <link rel="stylesheet" href="../shared/main.css">
        <script>window.__checks = []; window.__checksExpected = 3;</script>
        <script type="module" src="js/app.mjs?v=2#x"></script>
        </head><body>
        <div class="hero"></div>
        <img src="shot.png?cache=1">
        <img src="media/caf%C3%A9%20%C3%BC.png">
        <img src="file://\(root.path(percentEncoded: true))abs/pic.png">
        <div style="height: 3000px"></div>
        <img loading="lazy" src="lazy.png">
        <script>
          fetch('data/rows.json').then(r => r.json()).then(j => window.__checks.push('fetch:' + j.rows));
          const x = new XMLHttpRequest(); x.open('GET', 'data/rows.json');
          x.onload = () => window.__checks.push('xhr:' + x.status); x.send();
        </script>
        </body></html>
        """, "run 1/index.html", in: root)
        let model = page(DirectoryMacFileReader(root: URL(filePath: "/")))
        let file = URL(filePath: root.appending(path: "run 1/index.html").path)
        await open(model, file)
        #expect(model.problem == nil)
        await until { model.title == "Run 1" }
        #expect(model.title == "Run 1")
        #expect(model.url == file, "the bar keeps the Mac's file: address")
        let page = try await loaded(model)
        #expect(page.images == 4 && page.imagesOK == 4, "\(page) \(String(describing: model.macFiles?.counts))")
        #expect(Set(page.checks) == ["module:42", "fetch:3", "xhr:200"], "\(page)")
        let background = try await evaluate(model, "return getComputedStyle(document.querySelector('.hero')).backgroundImage")
        #expect(background.contains("cmux-mac-file://mac/") && background.contains("shared/bg.png"), "\(background)")
        await until { model.macFiles?.counts.failed == 0 && (model.macFiles?.counts.served ?? 0) >= 10 }
        #expect(model.macFiles?.counts.failed == 0)
    }

    // MARK: What used to keep a page from opening

    @Test func aPageOver24MiBStreamsAndOpens() async throws {
        let root = try Self.folder()
        var html = Data("<!doctype html><html><head><meta charset=utf-8><title>Big</title></head><body><p id=top>top</p><!--".utf8)
        html.append(Data(repeating: UInt8(ascii: "x"), count: 30 << 20))
        html.append(Data("--><p id=end>end</p></body></html>".utf8))
        try Self.write(html, "big.html", in: root)
        let model = page(DirectoryMacFileReader(root: URL(filePath: "/")))
        await open(model, URL(filePath: root.appending(path: "big.html").path))
        await until(seconds: 60) { !model.isLoading }
        #expect(model.problem == nil)
        #expect(model.title == "Big")
        #expect(try await evaluate(model, "return document.getElementById('end')?.textContent || ''") == "end")
        #expect((model.macFiles?.counts.bytes ?? 0) > 30 << 20)
    }

    @Test func aLatin1PageShowsItsOwnCharacters() async throws {
        let root = try Self.folder()
        var html = Data(#"<html><head><meta charset="iso-8859-1"><title>L</title></head><body><p id=w>caf"#.utf8)
        html.append(0xE9)
        html.append(Data("</p></body></html>".utf8))
        try Self.write(html, "latin1.html", in: root)
        let model = page(DirectoryMacFileReader(root: URL(filePath: "/")))
        await open(model, URL(filePath: root.appending(path: "latin1.html").path))
        #expect(model.problem == nil)
        #expect(try await evaluate(model, "return document.getElementById('w').textContent") == "caf\u{e9}")
    }

    @Test func aUTF8PageWithoutACharsetShowsItsCharacters() async throws {
        let root = try Self.folder()
        try Self.write("<html><body><p id=w>caf\u{e9} \u{2014} \u{1F600}</p></body></html>", "plain.html", in: root)
        let model = page(DirectoryMacFileReader(root: URL(filePath: "/")))
        await open(model, URL(filePath: root.appending(path: "plain.html").path))
        #expect(try await evaluate(model, "return document.getElementById('w').textContent") == "caf\u{e9} \u{2014} \u{1F600}")
    }

    /// A tab restored at launch asks before its Mac's link is up: the read waits for the link
    /// (the reader's wait) instead of showing a card.
    @Test func aPageAskedBeforeTheLinkIsUpOpensWhenItComes() async throws {
        let root = try Self.folder()
        try Self.write("<title>Later</title>", "later.html", in: root)
        let reader = LateReader(base: DirectoryMacFileReader(root: URL(filePath: "/")), upAfter: .milliseconds(800))
        let model = page(reader)
        await open(model, URL(filePath: root.appending(path: "later.html").path))
        await until { model.title == "Later" }
        #expect(model.problem == nil)
        #expect(model.title == "Later")
    }

    // MARK: Ranges: a video's first bytes, a seek

    @Test func rangesArePartialAndExact() async throws {
        let root = try Self.folder()
        let bytes = Data((0..<10_000).map { UInt8($0 % 251) })
        try Self.write(bytes, "blob.bin", in: root)
        try Self.write("<title>R</title>", "r.html", in: root)
        let model = page(DirectoryMacFileReader(root: URL(filePath: "/")))
        await open(model, URL(filePath: root.appending(path: "r.html").path))
        let result = try await evaluate(model, """
        const get = async (range) => {
          const r = await fetch('blob.bin', { headers: range ? { Range: range } : {} });
          const b = new Uint8Array(await r.arrayBuffer());
          return [r.status, r.headers.get('Content-Range') || '', b.length, b[0] ?? -1, b[b.length - 1] ?? -1].join(' ');
        };
        return [await get(null), await get('bytes=0-1'), await get('bytes=9990-'), await get('bytes=-5'), await get('bytes=20000-')].join('|');
        """)
        let parts = result.split(separator: "|").map(String.init)
        #expect(parts[0] == "200  10000 0 \(9999 % 251)")
        #expect(parts[1] == "206 bytes 0-1/10000 2 0 1")
        #expect(parts[2] == "206 bytes 9990-9999/10000 10 \(9990 % 251) \(9999 % 251)")
        #expect(parts[3] == "206 bytes 9995-9999/10000 5 \(9995 % 251) \(9999 % 251)")
        #expect(parts[4].hasPrefix("416 bytes */10000"))
    }

    // MARK: The link drops mid-read

    @Test func aDroppedReadGoesOnWhereItStopped() async throws {
        let root = try Self.folder()
        let bytes = Data((0..<600_000).map { UInt8(truncatingIfNeeded: $0 &* 7) })
        try Self.write(bytes, "big.bin", in: root)
        try Self.write("<title>D</title>", "d.html", in: root)
        let reader = DroppingReader(base: DirectoryMacFileReader(root: URL(filePath: "/"), chunk: 32 * 1024), dropAfterChunks: 5, path: "big.bin")
        let model = page(reader)
        await open(model, URL(filePath: root.appending(path: "d.html").path))
        let digest = try await evaluate(model, """
        const b = new Uint8Array(await (await fetch('big.bin')).arrayBuffer());
        let sum = 0; for (let i = 0; i < b.length; i++) sum = (sum * 31 + b[i]) >>> 0;
        return b.length + ':' + sum;
        """)
        var sum: UInt32 = 0
        for byte in bytes { sum = sum &* 31 &+ UInt32(byte) }
        #expect(digest == "\(bytes.count):\(sum)")
        #expect(model.macFiles?.counts.resumed == 1)
        #expect(reader.drops == 1)
    }

    // MARK: Many reads at once

    @Test func readsWaitTheirTurn() async throws {
        let root = try Self.folder()
        var body = ""
        for index in 0..<40 {
            try Self.write(Self.png(.init(hue: Double(index) / 40, saturation: 1, brightness: 1, alpha: 1)), "p/\(index).png", in: root)
            body += "<img src=\"p/\(index).png\" width=8 height=8>"
        }
        try Self.write("<title>Many</title>\(body)", "many.html", in: root)
        let reader = CountingReader(base: DirectoryMacFileReader(root: URL(filePath: "/")), delay: .milliseconds(30))
        let model = page(reader)
        await open(model, URL(filePath: root.appending(path: "many.html").path))
        let page = try await loaded(model)
        #expect(page.images == 40 && page.imagesOK == 40, "\(page)")
        #expect(reader.peak <= MacFileSchemeHandler.readLimit + 1, "at most the limit, plus the page's own document: \(reader.peak)")
        #expect(reader.peak >= 2, "reads overlap")
    }

    // MARK: What a page can't do

    /// A web page in the same tab never reads the Mac's files, whatever address it names.
    @Test func aWebPageNeverReadsTheMacsFiles() async throws {
        let root = try Self.folder()
        try Self.write("secret", "secret.txt", in: root)
        let reader = CountingReader(base: DirectoryMacFileReader(root: URL(filePath: "/")), delay: .zero)
        let model = page(reader)
        model.webView.loadHTMLString("<title>Web</title>", baseURL: URL(string: "https://example.com/"))
        await until { model.title == "Web" }
        let result = try await evaluate(model, """
        try { const r = await fetch('cmux-mac-file://mac\(root.path(percentEncoded: true))secret.txt'); return 'status ' + r.status + ' ' + (await r.text()); }
        catch (e) { return 'refused'; }
        """)
        #expect(!result.contains("secret"), "\(result)")
        #expect(reader.paths.isEmpty, "no read reached the Mac: \(reader.paths)")
    }

    @Test func aMissingFileSaysWhyOnTheCard() async throws {
        let root = try Self.folder()
        let model = page(DirectoryMacFileReader(root: URL(filePath: "/")))
        await open(model, URL(filePath: root.appending(path: "gone.html").path))
        await until { model.problem != nil }
        #expect(model.problem?.isMacOnly == true)
        #expect(model.problem?.macFile == .missing, "a file that isn't there is missing: \(String(describing: model.problem))")
    }

    /// The Mac's refusal code reaches the card through the real handler (not the error's text):
    /// a file cmux may not read is unreadable, never "gone" (Aziz's proof.html, 2026-12-19).
    @Test(arguments: [("unreadable", MacFileFailure.unreadable), ("forbidden", .notShared),
                      ("unknown_service", .macOutdated),
                      ("privacy", .privacy("macOS protects Desktop; allow cmux to access Desktop on this Mac to see it"))])
    func theMacsRefusalCodeIsTheCardsReason(code: String, failure: MacFileFailure) async throws {
        let refusal = MacFileRefusal(code: code, message: "macOS protects Desktop; allow cmux to access Desktop on this Mac to see it")
        let model = page(ClosureMacFileReader { _ in throw refusal })
        await open(model, URL(filePath: "/Users/aziz/Desktop/proof.html"))
        await until { model.problem != nil }
        #expect(model.problem?.macFile == failure, "\(code): \(String(describing: model.problem))")
        #expect(model.readingMacFile == nil, "the read is over")
        #expect(model.macFileFailures == 1)
    }

    /// The card's own retry keeps the card up while it reads (no blank page between tries),
    /// counts the failures it backs off by and keeps the person's failed-mirror line; a read that
    /// works shows the page and clears all three.
    @Test func theCardsRetryKeepsTheCardUntilThePageShows() async throws {
        let gate = FailGate()
        let model = page(ClosureMacFileReader { _ in
            try await Task.sleep(for: .milliseconds(50))
            if gate.fails { throw MacFileRefusal(code: "unreadable", message: "cmux on this Mac can't read this file") }
            return Data("<title>Proof</title><p>proof</p>".utf8)
        })
        let file = URL(filePath: "/Users/aziz/Desktop/proof.html")
        model.load(file)
        #expect(model.readingMacFile == file, "reading at once, before the Mac answers")
        await until { model.problem != nil }
        #expect(model.problem?.macFile == .unreadable && model.macFileFailures == 1)
        model.mirrorFailed = true
        model.retryMacFile()
        await until(seconds: 1) { model.problem == nil }
        #expect(model.problem?.macFile == .unreadable, "the card stays up while it reads again")
        #expect(model.readingMacFile == nil, "a quiet retry shows no loading card")
        await until { model.macFileFailures == 2 }
        #expect(model.macFileFailures == 2)
        #expect(model.mirrorFailed, "the card's own retry keeps what the person's Mirror tap said")
        gate.fails = false
        model.retryMacFile()
        await until { model.title == "Proof" }
        #expect(model.problem == nil && model.macFileFailures == 0 && !model.mirrorFailed)
        #expect(model.url == file)
    }

    @Test func aLinkToAFolderOpensItsIndex() async throws {
        let root = try Self.folder()
        try Self.write("<title>Index</title>", "site/index.html", in: root)
        try Self.write("<title>Top</title><a id=a href=\"site/\">site</a>", "top.html", in: root)
        let model = page(DirectoryMacFileReader(root: URL(filePath: "/")))
        await open(model, URL(filePath: root.appending(path: "top.html").path))
        _ = try await evaluate(model, "document.getElementById('a').click(); return ''")
        await until { model.title == "Index" }
        #expect(model.title == "Index")
        #expect(model.url?.isFileURL == true)
    }
}

// MARK: Readers that misbehave as a link does

/// No link for a while, then the Mac's files (as `LinkMacFileReader` waits for a link).
final class LateReader: MacFileReading, @unchecked Sendable {
    let base: any MacFileReading
    let up: ContinuousClock.Instant
    init(base: any MacFileReading, upAfter: Duration) {
        self.base = base
        up = .now.advanced(by: upAfter)
    }

    func open(path: String, macID: String?, offset: Int64, length: Int64?, modified: Int64?) async throws -> any MacFileBody {
        try await Task.sleep(until: up, clock: .continuous)
        return try await base.open(path: path, macID: macID, offset: offset, length: length, modified: modified)
    }
}

/// Whether a test's reader still refuses.
final class FailGate: @unchecked Sendable {
    private let lock = NSLock()
    private var failing = true
    var fails: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
}

/// Drops the first read of `path` after some chunks, as a link that goes away mid-file.
final class DroppingReader: MacFileReading, @unchecked Sendable {
    let base: any MacFileReading
    let dropAfterChunks: Int
    let path: String
    private let lock = NSLock()
    private var dropped = 0
    var drops: Int { lock.withLock { dropped } }

    init(base: any MacFileReading, dropAfterChunks: Int, path: String) {
        self.base = base
        self.dropAfterChunks = dropAfterChunks
        self.path = path
    }

    func open(path: String, macID: String?, offset: Int64, length: Int64?, modified: Int64?) async throws -> any MacFileBody {
        let body = try await base.open(path: path, macID: macID, offset: offset, length: length, modified: modified)
        let drop = path.hasSuffix("/" + self.path) && lock.withLock {
            guard dropped == 0 else { return false }
            dropped += 1
            return true
        }
        return drop ? Dropping(body, after: dropAfterChunks) : body
    }

    final class Dropping: MacFileBody, @unchecked Sendable {
        let body: any MacFileBody
        var left: Int
        init(_ body: any MacFileBody, after: Int) {
            self.body = body
            left = after
        }
        var size: Int64 { body.size }
        var offset: Int64 { body.offset }
        var modified: Int64? { body.modified }
        var tag: String? { body.tag }
        func next() async throws -> Data? {
            guard left > 0 else { throw MacFileRefusal(code: MacFileRefusal.stalled, message: "dropped") }
            left -= 1
            return try await body.next()
        }
        func cancel() async { await body.cancel() }
    }
}

/// Counts reads in flight (the most at once) and the paths read.
final class CountingReader: MacFileReading, @unchecked Sendable {
    let base: any MacFileReading
    let delay: Duration
    private let lock = NSLock()
    private var running = 0
    private var most = 0
    private var read: [String] = []
    var peak: Int { lock.withLock { most } }
    var paths: [String] { lock.withLock { read } }

    init(base: any MacFileReading, delay: Duration) {
        self.base = base
        self.delay = delay
    }

    func open(path: String, macID: String?, offset: Int64, length: Int64?, modified: Int64?) async throws -> any MacFileBody {
        lock.withLock {
            running += 1
            most = max(most, running)
            read.append(path)
        }
        if delay > .zero { try? await Task.sleep(for: delay) }
        do {
            let body = try await base.open(path: path, macID: macID, offset: offset, length: length, modified: modified)
            return Counted(body) { self.lock.withLock { self.running -= 1 } }
        } catch {
            lock.withLock { running -= 1 }
            throw error
        }
    }

    final class Counted: MacFileBody, @unchecked Sendable {
        let body: any MacFileBody
        var ended: (() -> Void)?
        init(_ body: any MacFileBody, ended: @escaping () -> Void) {
            self.body = body
            self.ended = ended
        }
        var size: Int64 { body.size }
        var offset: Int64 { body.offset }
        var modified: Int64? { body.modified }
        var tag: String? { body.tag }
        func next() async throws -> Data? { try await body.next() }
        func cancel() async {
            ended?()
            ended = nil
            await body.cancel()
        }
    }
}
#endif
