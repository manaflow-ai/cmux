import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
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

    /// `documentFinished()` pushes the self-healing `ensureAndApplyScript(seeThrough: true)` on a
    /// Chromium page so a missed document-start bootstrap recovers `#cmux-theme` and font smoothing;
    /// later non-forced theme pushes keep sending only the compact `applyScript`.
    @Test func documentFinishedSelfHealsWebThemeBootstrapOnChromium() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("page-doc-start-heal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("<!doctype html><title>Page</title>".utf8).write(to: root.appendingPathComponent("index.html"))

        let hosting = FakeChromiumHosting()
        let view = try #require(PageWebView(descriptor: descriptor, root: root, routes: [], chromium: hosting))
        view.chromiumClock = PageTestClock.never
        defer { view.close() }
        await view.chromiumStart?.value
        let page = try #require(hosting.made.first)

        let healed: String? = await PageTestWait.value("finished theme") { done in
            page.onCall = {
                let exprs = page.calls.filter { $0.method == "Runtime.evaluate" }.compactMap { $0.params["expression"] as? String }
                if let match = exprs.last(where: { $0.contains("window.cmuxTheme.apply(") }) { done(match) }
            }
            page.onEvent?(.devTools(#"{"method":"Page.frameNavigated","params":{"frame":{"id":"A","url":"\#(descriptor.url().absoluteString)"}}}"#))
            page.onEvent?(.devTools(#"{"method":"Page.loadEventFired","params":{"timestamp":1}}"#))
        }
        let finishedScript = try #require(healed)
        #expect(finishedScript.contains(WebTheme.seeThroughPageScript))
        #expect(finishedScript.contains(WebTheme.bootstrapScript))
        #expect(finishedScript.contains("window.cmuxTheme.bootstrapped"))

        let callsBeforeUpdate = page.calls.count
        let updated: String? = await PageTestWait.value("updated theme") { done in
            page.onCall = {
                let exprs = page.calls.dropFirst(callsBeforeUpdate)
                    .filter { $0.method == "Runtime.evaluate" }
                    .compactMap { $0.params["expression"] as? String }
                if let match = exprs.last(where: { $0.contains("window.cmuxTheme.apply(") }) { done(match) }
            }
            let scope = ThemeScope(level: .workspace)
            scope.setOverride(ThemeSpec("chromium-update"), input: ThemeInput(background: ThemeRGB(hex: 0x223344), foreground: ThemeRGB(hex: 0xEEEEEE)))
            let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
            scope.root(host)
            host.addSubview(view)
        }
        let updateScript = try #require(updated)
        #expect(!updateScript.contains(WebTheme.bootstrapScript), "subsequent theme updates stay compact")
    }
}
