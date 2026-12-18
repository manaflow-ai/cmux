@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextFiles
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

/// Verifies that the Markdown page host resolves `file://` absolute paths, serves absolute local
/// images within the document folder or workspace roots (preserving symlink/traversal boundaries),
/// and opens `.html`/`.htm` links as rendered browser pages.
@MainActor
struct MarkdownFileLinksAndLocalImagesTests {
    private final class Host: FilePageHosting {
        var roots: FileWorkspaceRoots
        var remoteImages = false
        var confirmResult = false
        private(set) var openedFiles: [URL] = []
        private(set) var confirmed: [(url: URL, userGesture: Bool)] = []

        init(roots: FileWorkspaceRoots = FileWorkspaceRoots(folders: [])) {
            self.roots = roots
        }

        func recents() -> JSONValue { ["items": []] }
        func record(_: URL) {}
        func chooseFile(start _: URL?) async -> URL? { nil }
        func look() -> JSONValue { .object([:]) }
        func listenLook(_: @escaping @MainActor (JSONValue) -> Void) -> () -> Void { {} }
        func setPreference(key _: String, value _: JSONValue, by _: SettingWriter) async throws {}
        func opened(_: URL) {}
        func openExternal(_: URL) {}
        func openFile(_ url: URL) { openedFiles.append(url) }
        func openAppLink(_: URL) -> Bool { false }
        func isRecent(_: String) -> Bool { false }
        func confirmOpen(_ url: URL, userGesture: Bool) async -> Bool {
            confirmed.append((url, userGesture))
            return userGesture && confirmResult
        }
        func edited(_: URL, text _: String, baseHash _: String?, writable _: Bool) -> RecoveryDraftAcceptance { .kept }
        func saved(_: URL, hash _: String) {}
    }

    private final class NoRemoteImages: RemoteImageFetching {
        func fetch(_: URL) async -> PageResource? { nil }
    }

    private static func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.resolvingSymlinksInPath()
    }

    @Test func resolveLinksHandlesAbsolutePathsInsideFolderRootsAndOutsideWithoutLeakingExistence() async throws {
        let docDir = try Self.makeTempDir("md-links-doc")
        let rootDir = try Self.makeTempDir("md-links-root")
        let outsideDir = try Self.makeTempDir("md-links-outside")
        defer {
            try? FileManager.default.removeItem(at: docDir)
            try? FileManager.default.removeItem(at: rootDir)
            try? FileManager.default.removeItem(at: outsideDir)
        }

        let doc = docDir.appending(path: "motion_previews_gifs.md")
        let siblingHTML = docDir.appending(path: "side-by-side-dark.html")
        let siblingMD = docDir.appending(path: "other.md")
        let missingSibling = docDir.appending(path: "missing.html")
        let rootMD = rootDir.appending(path: "guide.md")
        let outsideExisting = outsideDir.appending(path: "secret.html")
        let outsideMissing = outsideDir.appending(path: "nope.html")
        try Data("# Motion\n".utf8).write(to: doc)
        try Data("<!doctype html><h1>Preview</h1>".utf8).write(to: siblingHTML)
        try Data("# Other\n".utf8).write(to: siblingMD)
        try Data("# Root Guide\n".utf8).write(to: rootMD)
        try Data("<!doctype html><h1>Outside</h1>".utf8).write(to: outsideExisting)

        let host = Host(roots: FileWorkspaceRoots(folders: [rootDir.path]))
        let provider = FilePageProvider(kind: .markdown, file: doc, host: host, libraries: nil, images: NoRemoteImages())
        defer { provider.close() }
        let context = PageCallContext(page: FilePageKind.markdown.namespace)

        let answer = try await provider.call(
            FilePageKind.markdown.op("resolveLinks"),
            params: [
                "from": .string(doc.path),
                "paths": .array([
                    .string(siblingHTML.path),
                    .string(siblingMD.path),
                    .string(missingSibling.path),
                    .string(rootMD.path),
                    .string(outsideExisting.path),
                    .string(outsideMissing.path),
                    .string("../outside.html"),
                ]),
            ],
            context: context
        )
        let links = try #require(answer["links"]?.objectValue)

        // Existing sibling HTML and Markdown files resolve as existing inside folder.
        #expect(links[siblingHTML.path]?["exists"]?.boolValue == true)
        #expect(links[siblingHTML.path]?["kind"]?.stringValue == "file")
        #expect(links[siblingHTML.path]?["path"]?.stringValue == siblingHTML.path)
        #expect(links[siblingHTML.path]?["outside"] == nil)

        #expect(links[siblingMD.path]?["exists"]?.boolValue == true)
        #expect(links[siblingMD.path]?["kind"]?.stringValue == "markdown")
        #expect(links[siblingMD.path]?["outside"] == nil)

        // Missing sibling inside folder reports exists: false (not outside).
        #expect(links[missingSibling.path]?["exists"]?.boolValue == false)
        #expect(links[missingSibling.path]?["outside"] == nil)

        // Markdown inside workspace root but outside granted folder marks outside: true so clicking asks confirmation.
        #expect(links[rootMD.path]?["exists"]?.boolValue == true)
        #expect(links[rootMD.path]?["kind"]?.stringValue == "markdown")
        #expect(links[rootMD.path]?["outside"]?.boolValue == true)

        // Outside absolute paths report identical outside: true whether they exist or not (no existence oracle).
        #expect(links[outsideExisting.path]?["exists"]?.boolValue == false)
        #expect(links[outsideExisting.path]?["outside"]?.boolValue == true)
        #expect(links[outsideExisting.path]?["path"]?.stringValue == outsideExisting.path)
        #expect(links[outsideMissing.path]?["exists"]?.boolValue == false)
        #expect(links[outsideMissing.path]?["outside"]?.boolValue == true)
        #expect(links[outsideMissing.path]?["path"]?.stringValue == outsideMissing.path)

        // Out-of-bounds relative traversal stays exists: false without outside.
        #expect(links["../outside.html"]?["exists"]?.boolValue == false)
        #expect(links["../outside.html"]?["outside"] == nil)

        // Resolved in-folder markdown file is granted for in-place open.
        let opened = try await provider.call(
            FilePageKind.markdown.op("open"),
            params: ["path": .string(siblingMD.path)],
            context: context
        )
        #expect(opened["path"]?.stringValue == siblingMD.path)
    }

    @Test func openLinkOpensInFolderHTMLDirectlyAndConfirmsOutsideFilesBeforeProbingDisk() async throws {
        let docDir = try Self.makeTempDir("md-openlink-doc")
        let outsideDir = try Self.makeTempDir("md-openlink-outside")
        defer {
            try? FileManager.default.removeItem(at: docDir)
            try? FileManager.default.removeItem(at: outsideDir)
        }

        let doc = docDir.appending(path: "index.md")
        let siblingHTML = docDir.appending(path: "side-by-side-dark.html")
        let siblingHTM = docDir.appending(path: "legacy.htm")
        let outsideHTML = outsideDir.appending(path: "external.html")
        let outsideMissing = outsideDir.appending(path: "missing.html")
        try Data("# Index\n".utf8).write(to: doc)
        try Data("<!doctype html><h1>Dark</h1>".utf8).write(to: siblingHTML)
        try Data("<!doctype html><h1>HTM</h1>".utf8).write(to: siblingHTM)
        try Data("<!doctype html><h1>Outside</h1>".utf8).write(to: outsideHTML)

        // HTML and HTM route to rendered browser pages (never raw source editor).
        #expect(FilePageOpener.route(for: siblingHTML, userChose: true) == .renderedPage)
        #expect(FilePageOpener.route(for: siblingHTM, userChose: true) == .renderedPage)

        let host = Host()
        let provider = FilePageProvider(kind: .markdown, file: doc, host: host, libraries: nil, images: NoRemoteImages())
        defer { provider.close() }
        let page = PageCallContext(page: FilePageKind.markdown.namespace)
        let clicked = PageCallContext(page: FilePageKind.markdown.namespace, userGesture: true)

        // In-folder HTML opens immediately with no confirmation sheet.
        _ = try await provider.call(
            FilePageKind.markdown.op("openLink"),
            params: [
                "path": .string(doc.path),
                "href": .string(siblingHTML.absoluteString),
                "kind": "file",
                "target": .string(siblingHTML.path),
            ],
            context: clicked
        )
        #expect(host.openedFiles == [siblingHTML])
        #expect(host.confirmed.isEmpty)

        // Outside file without user gesture fails with cancelled before probing existence (same error for existing and missing).
        for candidate in [outsideHTML, outsideMissing] {
            do {
                _ = try await provider.call(
                    FilePageKind.markdown.op("openLink"),
                    params: [
                        "path": .string(doc.path),
                        "href": .string(candidate.absoluteString),
                        "kind": "file",
                        "target": .string(candidate.path),
                    ],
                    context: page
                )
                Issue.record("expected cancelled for unconfirmed outside link \(candidate.path)")
            } catch let error as PageError {
                #expect(error.code == PageError.cancelled.code)
            }
        }
        #expect(host.openedFiles == [siblingHTML])

        // Once the user clicks and confirms, the outside HTML opens.
        host.confirmResult = true
        _ = try await provider.call(
            FilePageKind.markdown.op("openLink"),
            params: [
                "path": .string(doc.path),
                "href": .string(outsideHTML.absoluteString),
                "kind": "file",
                "target": .string(outsideHTML.path),
            ],
            context: clicked
        )
        #expect(host.openedFiles == [siblingHTML, outsideHTML])
    }

    @Test func localAbsoluteImagesServeFromFolderAndRootsAndBlockEscapes() async throws {
        let docDir = try Self.makeTempDir("md-absimg-doc")
        let rootDir = try Self.makeTempDir("md-absimg-root")
        let outsideDir = try Self.makeTempDir("md-absimg-outside")
        defer {
            try? FileManager.default.removeItem(at: docDir)
            try? FileManager.default.removeItem(at: rootDir)
            try? FileManager.default.removeItem(at: outsideDir)
        }

        let doc = docDir.appending(path: "motion.md")
        let folderGIF = docDir.appending(path: "my preview+1.gif")
        let rootPNG = rootDir.appending(path: "diagram.png")
        let outsidePNG = outsideDir.appending(path: "secret.png")
        let symlinkEscape = docDir.appending(path: "escape.png")
        let folderTXT = docDir.appending(path: "notes.txt")

        let gifBytes = Data("GIF89a".utf8)
        let pngBytes = Data([0x89, 0x50, 0x4E, 0x47])
        try Data("# Motion\n".utf8).write(to: doc)
        try gifBytes.write(to: folderGIF)
        try pngBytes.write(to: rootPNG)
        try pngBytes.write(to: outsidePNG)
        try FileManager.default.createSymbolicLink(at: symlinkEscape, withDestinationURL: outsidePNG)
        try Data("not an image".utf8).write(to: folderTXT)

        let host = Host(roots: FileWorkspaceRoots(folders: [rootDir.path]))
        let provider = FilePageProvider(kind: .markdown, file: doc, host: host, libraries: nil, images: NoRemoteImages())
        defer { provider.close() }
        let context = PageCallContext(page: FilePageKind.markdown.namespace)

        let config = try await provider.call(FilePageKind.markdown.op("config"), params: [:], context: context)
        let assetBase = try #require(config["assetBase"]?.stringValue)
        let token = provider.assetToken

        func requestAbsolute(_ imagePath: String, useToken: String = token) throws -> PageResourceRequest {
            var components = try #require(URLComponents(string: assetBase))
            components.queryItems = [URLQueryItem(name: "path", value: imagePath)]
            let url = try #require(components.url)
            return PageResourceRequest(prefix: MarkdownPageResource.asset, path: [useToken], url: url)
        }

        // Absolute GIF inside document folder (with space and + in filename) loads cleanly.
        let loadedGIF = await provider.resource(for: try requestAbsolute(folderGIF.path))
        #expect(loadedGIF?.mimeType == "image/gif")
        #expect(loadedGIF?.data == gifBytes)

        // Absolute PNG inside workspace root loads cleanly.
        let loadedRoot = await provider.resource(for: try requestAbsolute(rootPNG.path))
        #expect(loadedRoot?.mimeType == "image/png")
        #expect(loadedRoot?.data == pngBytes)

        // Relative image still works.
        let relURL = try #require(URL(string: assetBase + "my%20preview%2B1.gif"))
        let loadedRel = await provider.resource(for: PageResourceRequest(
            prefix: MarkdownPageResource.asset,
            path: [token, "my preview+1.gif"],
            url: relURL
        ))
        #expect(loadedRel?.mimeType == "image/gif")
        #expect(loadedRel?.data == gifBytes)

        // Outside image, symlink escape, non-image file, traversal, and wrong token are all refused.
        #expect(await provider.resource(for: try requestAbsolute(outsidePNG.path)) == nil)
        #expect(await provider.resource(for: try requestAbsolute(symlinkEscape.path)) == nil)
        #expect(await provider.resource(for: try requestAbsolute(folderTXT.path)) == nil)
        #expect(await provider.resource(for: try requestAbsolute(docDir.path + "/../" + outsideDir.lastPathComponent + "/secret.png")) == nil)
        #expect(await provider.resource(for: try requestAbsolute(folderGIF.path, useToken: "wrong-token")) == nil)
    }
}
