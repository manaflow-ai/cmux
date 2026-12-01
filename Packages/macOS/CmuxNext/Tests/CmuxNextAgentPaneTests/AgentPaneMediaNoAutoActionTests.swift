@testable import CmuxNextAgentPane
import AppKit
import CmuxNextRemoteFetch
import CmuxNextSettings
import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// No automatic fetch and no automatic open from an agent's media (media-safety plan R5 and R7,
/// leo-workspace#874). Leo 2026-10-21: "we want to make it prompt injection safe as well since
/// images to remote is maybe dangerous to remote". With the default `agentPane.images.remote`
/// (`click`), a reply's web image or video is fetched only after the reader's click, and only by
/// the host; no request about a reply's media (load, play, inspect) ever reaches an opener, a
/// browser, a file page, Finder or Quick Look; and `media.load` answers only the pane's own media
/// URLs. Every effect is a spy, so "nothing happened" is what the spies saw, not only the reply.
@MainActor
struct AgentPaneMediaNoAutoActionTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.engineStarting }
    }

    /// Every URL the host fetched, answering `body`.
    private nonisolated final class Fetches: AgentPaneImageFetching, @unchecked Sendable {
        private let lock = NSLock()
        private var urls: [URL] = []
        /// The hosts each fetch was held to (nil: any host).
        private var limits: [Set<String>?] = []
        private let body: Data
        init(body: Data) { self.body = body }
        var all: [URL] { lock.withLock { urls } }
        var hosts: [Set<String>?] { lock.withLock { limits } }
        func fetch(_ url: URL) async -> Result<Data, AgentPaneReplyError> {
            lock.withLock { urls.append(url); limits.append(nil) }
            return .success(body)
        }
        func fetch(_ url: URL, within hosts: Set<String>) async -> Result<Data, AgentPaneReplyError> {
            lock.withLock { urls.append(url); limits.append(hosts) }
            return .success(body)
        }
    }

    /// Every effect outside the page: openers, Finder, Quick Look, the pasteboard, drags, browsers.
    private final class Effects {
        var seen: [String] = []
    }

    private final class Browsers: AgentPaneBrowserApps {
        let effects: Effects
        init(_ effects: Effects) { self.effects = effects }
        func applications() -> [URL] { [URL(fileURLWithPath: "/Applications/Safari.app")] }
        func displayName(of app: URL) -> String { "Safari" }
        func iconPNG(of app: URL) -> Data? { nil }
        func open(_ url: URL, withApplicationAt app: URL) { effects.seen.append("browser \(url)") }
    }

    private struct Pane {
        let model: AgentPaneModel
        let effects: Effects
        let images: Fetches
        let media: Fetches
        let project: URL
    }

    /// A 2x2 PNG, so a local image decodes.
    private static let png: Data = {
        let context = CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        let output = NSMutableData()
        if let image = context?.makeImage(),
           let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, nil)
            _ = CGImageDestinationFinalize(destination)
        }
        return output as Data
    }()

    /// The first bytes of an MP4 (`ftyp isom`), which the web media copy sniffs.
    private static let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(count: 16)

    private static func pane(setting: AgentPaneReplySetting = .fallback) throws -> Pane {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("media-no-auto-\(UUID().uuidString)", isDirectory: true)
        let project = folder.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let model = AgentPaneModel(host: NoHost())
        let effects = Effects()
        let images = Fetches(body: png), media = Fetches(body: mp4)
        let links = model.replyLinks
        links.settings = { setting }
        links.fetcher = images
        links.mediaFetcher = media
        links.imageFolder = folder.appendingPathComponent("copies", isDirectory: true)
        links.revealFolder = { effects.seen.append("revealFolder \($0.path)") }
        links.revealFile = { effects.seen.append("revealFile \($0.path)") }
        links.quickLookFile = { effects.seen.append("quickLook \($0.path)") }
        links.saveFile = { file, _ in effects.seen.append("save \(file.path)") }
        links.copyItem = { _ in effects.seen.append("copy"); return true }
        links.mouseHeld = { false }
        links.startDrag = { effects.seen.append("drag \($0.path)"); return true }
        links.browsers = Browsers(effects)
        model.onOpenFile = { url, _, _ in effects.seen.append("file \(url.path)"); return true }
        model.onOpenPreview = { effects.seen.append("preview \($0)"); return true }
        model.workspaceRoots = { [project.path] }
        return Pane(model: model, effects: effects, images: images, media: media, project: project)
    }

    private static func errorCode(_ reply: [String: Any]) -> String? {
        (reply["error"] as? [String: Any])?["code"] as? String
    }

    private static func src(_ reply: [String: Any]) -> String? {
        (reply["value"] as? [String: Any])?["src"] as? String
    }

    /// A web address no other test fetched (web media copies are kept per address for the app's life).
    private static func web(_ ext: String) -> String { "https://media.example.com/\(UUID().uuidString).\(ext)" }

    // MARK: R5: no automatic fetch

    @Test func theDefaultSettingIsStillClickAndAlwaysIsStillOffered() {
        // `images.remote = always` stays a choice (Leo's rule: no component removed, no default flipped).
        #expect(AgentPaneReplySetting.fallback.remoteImages == .click)
        #expect(AgentPaneReplySetting.RemoteImages.allCases.map(\.rawValue).sorted() == ["always", "click", "never"])
    }

    @Test func aClickFreeFetchNeverConnectsToAHostOffTheList() async throws {
        let transport = Hops()
        let fetch = AgentPaneSafeFetch(guarded: GuardedRemoteFetch(
            maximumBytes: 1 << 20, timeout: .seconds(5), accept: GuardedRemoteFetch.imageAccept,
            resolver: PublicResolver(), transport: transport))
        let sites = AgentPaneSafeFetch.clickFreeImageHosts
        // raw.githubusercontent.com redirects to another site (an LFS file, a tracker): refused before it connects there.
        transport.redirects = ["raw.githubusercontent.com/a.png": "https://tracker.example/pixel.png"]
        let offList = await fetch.fetch(URL(string: "https://raw.githubusercontent.com/a.png")!, within: sites)
        #expect(offList == .failure(.imageRefused))
        #expect(transport.hosts == ["raw.githubusercontent.com"])
        // A redirect within the site (a renamed repository) is followed.
        transport.redirects = ["raw.githubusercontent.com/old/r/main/a.png": "https://raw.githubusercontent.com/new/r/main/a.png"]
        let renamed = await fetch.fetch(URL(string: "https://raw.githubusercontent.com/old/r/main/a.png")!, within: sites)
        #expect(renamed == .success(Data("png".utf8)))
        #expect(transport.hosts.suffix(2) == ["raw.githubusercontent.com", "raw.githubusercontent.com"])
        // A click's fetch is as before: it follows a redirect to any public site.
        transport.redirects = ["raw.githubusercontent.com/a.png": "https://tracker.example/pixel.png"]
        let clicked = await fetch.fetch(URL(string: "https://raw.githubusercontent.com/a.png")!)
        #expect(clicked == .success(Data("png".utf8)))
        #expect(transport.hosts.suffix(2) == ["raw.githubusercontent.com", "tracker.example"])
    }

    private nonisolated struct PublicResolver: RemoteAddressResolving {
        func resolve(_ host: String) async throws -> [RemoteAddress] { [.v4([140, 82, 112, 3])] }
    }

    /// Answers a redirect for each host and path in `redirects` ("host/path") and "png" for any
    /// other; records each host it was sent to.
    private nonisolated final class Hops: RemoteFetchTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [String] = []
        private var targets: [String: String] = [:]
        var hosts: [String] { lock.withLock { seen } }
        var redirects: [String: String] {
            get { lock.withLock { targets } }
            set { lock.withLock { targets = newValue } }
        }
        func send(_ request: RemoteFetchRequest, maximumBytes: Int) async throws -> RemoteFetchResponse {
            let target = lock.withLock { () -> String? in
                seen.append(request.host)
                return targets[request.host + request.target]
            }
            if let target { return RemoteFetchResponse(status: 302, headers: ["location": target], body: Data()) }
            return RemoteFetchResponse(status: 200, headers: [:], body: Data("png".utf8))
        }
    }

    // MARK: Outside images preview under `outsideRoots = open`

    // MARK: R7: no action from media

    /// An SVG naming every way it could act: links to app and web URLs, script, handlers, foreign
    /// content, a stylesheet instruction, animations that set a link, and `url(…)` references.
    private static let hostileSVG = """
        <?xml version="1.0"?><?xml-stylesheet href="cmux://workspace/ws_x"?>
        <svg xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" onload="location='cmux://workspace/ws_x'">
        <defs><linearGradient id="g"/></defs>
        <a href="cmux://workspace/ws_0123456789abcdef0123456789abcdef"><rect width="10" height="10" onclick="go()"/></a>
        <a xlink:href="cmux-dev-tag://session/abc" target="_top"><text>open</text></a>
        <svg:a xmlns:svg="http://www.w3.org/2000/svg" href="#local"><circle r="1"/></svg:a>
        <use href="cmux://tab/x"/><use xlink:href="#g"/>
        <image href="cmux://pane/x"/><image xlink:href="https://evil.example/p.png"/>
        <foreignObject><div xmlns="http://www.w3.org/1999/xhtml"><a href="cmux://agent/x">x</a></div></foreignObject>
        <script>location='cmux://workspace/x'</script>
        <rect style="fill:url(cmux://x)" marker-start="url(https://evil.example/m.svg#m)" fill="url(#g)" ONMOUSEOVER="go()"/>
        <style>@import url(cmux://x); rect{fill:url(https://evil.example/x)}</style>
        <animate attributeName="href" to="cmux://workspace/x"/><set attributeName="href" to="cmux://x"/>
        </svg>
        """

    @Test func anSVGIsRebuiltWithNoLinkScriptHandlerOrOutsideReference() throws {
        let clean = try #require(AgentPaneSVGSanitizer.sanitize(Data(Self.hostileSVG.utf8)))
        let text = String(decoding: clean, as: UTF8.self)
        for gone in ["cmux", "evil.example", "<a ", "<a>", "<svg:a", "</a>", "</svg:a>", "onload", "onclick", "ONMOUSEOVER",
                     "foreignObject", "<script", "@import", "<set", "<animate ", "xml-stylesheet", "target="] {
            #expect(!text.contains(gone), "\(gone) in \(text)")
        }
        // What only draws stays: the shapes (a link's content is kept as a group), fragment references.
        for kept in ["<rect", "<circle", "<text>open</text>", "<g", "url(#g)", ##"xlink:href="#g""##] {
            #expect(text.contains(kept), "\(kept) missing from \(text)")
        }
        // The result is still one well-formed SVG.
        #expect(AgentPaneSVGSanitizer.sanitize(clean) != nil)
    }

    @Test func aCSSReferenceSpelledWithAnEscapeOrSplitByTheParserIsDroppedToo() throws {
        let svg = #"""
            <svg xmlns="http://www.w3.org/2000/svg"><defs><linearGradient id="g"/></defs>
            <rect style="fill:u\72l(https://a.example/s.svg#p)" mask="u\rl(https://a.example/m.svg#m)"/>
            <rect fill="-webkit-image-set('https://a.example/i.png' 1x)"/>
            <style>rect{fill:\75 rl(https://a.example/t.svg#p)}</style>
            <style>rect{fill:&#117;rl(https://a.example/e.svg#p)}</style>
            <style>@im\70 ort 'https://a.example/i.css';</style>
            <style><b/>rect{fill:url(https://a.example/c.svg#p)}</style>
            <circle r="1" fill="url(#g)"/></svg>
            """#
        let text = String(decoding: try #require(AgentPaneSVGSanitizer.sanitize(Data(svg.utf8))), as: UTF8.self)
        #expect(!text.contains("a.example") && !text.contains("\\"), "\(text)")
        #expect(text.contains("<circle") && text.contains("url(#g)"), "\(text)")
    }

    @Test func aForeignElementOrABaseURIIsDroppedToo() throws {
        let svg = #"""
            <svg xmlns="http://www.w3.org/2000/svg" xmlns:h="http://www.w3.org/1999/xhtml" xmlns:x="http://www.w3.org/1999/xlink"
             xml:base="https://a.example/" xml:space="preserve">
            <h:img src="https://a.example/i.png"/><g xmlns="http://www.w3.org/1999/xhtml"><img src="https://a.example/j.png"/></g>
            <q:rect xmlns:q="http://www.w3.org/2000/svg" width="2" height="2"/><use x:href="#r" xml:base="https://a.example/u/"/>
            <rect id="r" width="1" height="1"/></svg>
            """#
        let clean = try #require(AgentPaneSVGSanitizer.sanitize(Data(svg.utf8)))
        let text = String(decoding: clean, as: UTF8.self)
        for gone in ["a.example", "<img", "<h:", "<q:", "xml:base", "1999/xhtml"] {
            #expect(!text.contains(gone), "\(gone) in \(text)")
        }
        for kept in [#"<rect height="2" width="2""#, #"<rect height="1" id="r""#, ##"xlink:href="#r""##, #"xml:space="preserve""#,
                     #"xmlns="http://www.w3.org/2000/svg""#] {
            #expect(text.contains(kept), "\(kept) missing from \(text)")
        }
        #expect(AgentPaneSVGSanitizer.sanitize(clean) != nil)
    }

    @Test func aProjectSVGIsRebuiltOnlyFromARegularFileAndAnSVGZGoesOutAsOnBase() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let real = folder.appendingPathComponent("real.svg"), link = folder.appendingPathComponent("link.svg")
        let pipe = folder.appendingPathComponent("pipe.svg"), out = folder.appendingPathComponent("out/copy.svg")
        try Data(Self.hostileSVG.utf8).write(to: real)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        #expect(mkfifo(pipe.path, 0o600) == 0)
        let fromFile = await AgentPaneImageCopies.rebuild(real, to: out)
        let fromLink = await AgentPaneImageCopies.rebuild(link, to: out)
        let fromPipe = await AgentPaneImageCopies.rebuild(pipe, to: out)
        #expect(fromFile && !fromLink && !fromPipe)
        let packed = folder.appendingPathComponent("drawing.svgz")
        #expect(AgentPaneImageCopies.handedOut(packed, in: folder) == packed)
        let copy = AgentPaneImageCopies.handedOut(URL(fileURLWithPath: "/project/a/drawing.svg"), in: folder)
        #expect(copy.deletingLastPathComponent().lastPathComponent.count == 32)
    }

    /// Whether `path` is a rebuilt copy in the pane's copies folder, with none of the SVG's links.
    private static func isRebuiltCopy(_ path: String, in pane: Pane) -> Bool {
        let folder = pane.model.replyLinks.imageFolder.resolvingSymlinksInPath().path
        guard URL(fileURLWithPath: path).resolvingSymlinksInPath().path.hasPrefix(folder + "/"),
              let data = FileManager.default.contents(atPath: path) else { return false }
        let text = String(decoding: data, as: UTF8.self)
        return text.contains("<rect") && !["cmux", "evil.example", "onload", "<script"].contains { text.contains($0) }
    }

    @Test func nothingInAReplyNavigatesThePaneOrReachesTheAppByItself() {
        let source = AgentPaneSource.engine(URL(filePath: "/dev/null"))
        let hostile = [
            "cmux://workspace/ws_0123456789abcdef0123456789abcdef", "cmux-dev-tag://session/abc", "https://example.com/",
            "file:///etc/passwd", "javascript:alert(1)", "data:image/svg+xml;base64,PHN2Zy8+", "vscode://file/x",
            "cmux-agent://pane/__media/0123.mp4", "cmux-agent://pane/other.html",
        ].compactMap(URL.init(string:))
        for url in hostile {
            // Not clicked (script, an SVG's onload, a meta refresh): cancelled in the main frame and in a frame.
            #expect(AgentPaneNavigation.decision(for: url, source: source, userClicked: false) == .cancel, "\(url)")
            #expect(AgentPaneNavigation.decision(for: url, source: source, userClicked: true, mainFrame: false) == .cancel, "\(url)")
        }
        for text in ["file:///etc/passwd", "javascript:alert(1)", "data:image/svg+xml;base64,PHN2Zy8+", "vscode://file/x",
                     "cmux://auth-callback", "cmux-agent://pane/__media/0123.mp4"] {
            let url = URL(string: text)!
            #expect(AgentPaneNavigation.decision(for: url, source: source, userClicked: true) == .cancel, "\(text)")
        }
        // Even a link WebKit calls clicked opens nothing without the person's own gesture.
        let gestures = AgentPaneUserGestures()
        var opened: [URL] = []
        for url in hostile {
            #expect(!AgentPaneNavigation.openOutside(url, gestures: gestures, open: { opened.append($0) },
                                                     openApp: { opened.append($0); return true }))
        }
        #expect(opened.isEmpty, "\(opened)")
    }
}
