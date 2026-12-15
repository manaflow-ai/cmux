import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import Foundation
import Testing
import WebKit

/// A page constructed before joining its workspace/room `ThemeScope` must refresh its
/// document-start theme script (for both WebKit and Chromium) as soon as it moves into the
/// scoped view hierarchy or changes `themeSurface`, without leaving stale `ThemeScope.app`
/// scripts behind.
@MainActor @Suite(.serialized) struct PageWebViewDocumentStartThemeTests {
    private let descriptor = PageDescriptor(id: "test.doc-start-theme", resource: "doc-start-theme", namespaces: [])

    @Test func documentStartThemeRefreshesWhenJoiningWorkspaceScopeAndChangingSurface() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("page-doc-start-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))

        let page = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], chromium: nil))
        defer { page.close() }
        let initialScripts = page.webView.configuration.userContentController.userScripts.filter {
            $0.source.hasPrefix(PageWebView.documentStartThemeMarker)
        }
        #expect(initialScripts.count == 1)

        let workspace = ThemeScope(level: .workspace)
        workspace.setOverride(
            ThemeSpec("doc-start-custom"),
            input: ThemeInput(background: ThemeRGB(hex: 0x1A2B3C), foreground: ThemeRGB(hex: 0xEEEEEE))
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        workspace.root(host)

        host.addSubview(page)

        let expectedWorkspace = PageWebView.documentStartThemeMarker + page.currentTheme().applyScript
        let afterAttach = page.webView.configuration.userContentController.userScripts.filter {
            $0.source.hasPrefix(PageWebView.documentStartThemeMarker)
        }
        #expect(afterAttach.count == 1)
        #expect(afterAttach.first?.source == expectedWorkspace)
        // Chromium gets each WebKit user script as a new-document script, wrapped to return in subframes.
        let chromiumWorkspace = PageChromiumDocumentScripts.chromiumSource((expectedWorkspace, false, true))
        #expect(page.currentChromiumDocumentScripts().sources.contains(chromiumWorkspace))

        page.themeSurface = .agentPane
        let expectedAgentSurface = PageWebView.documentStartThemeMarker + page.currentTheme().applyScript
        let afterSurface = page.webView.configuration.userContentController.userScripts.filter {
            $0.source.hasPrefix(PageWebView.documentStartThemeMarker)
        }
        #expect(afterSurface.count == 1)
        #expect(afterSurface.first?.source == expectedAgentSurface)
    }
}
