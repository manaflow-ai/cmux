import AppKit
import CmuxAgentChat
import CmuxSettings
import Combine
import WebKit
import XCTest

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@MainActor
final class MarkdownPanelTests: XCTestCase {
    @MainActor
    private final class RenderingActionRecorder {
        typealias Action = MarkdownWebRenderingCoordinator.Action

        let stream: AsyncStream<Action>
        private let continuation: AsyncStream<Action>.Continuation
        private(set) var actions: [Action] = []

        init() {
            let events = AsyncStream<Action>.makeStream()
            stream = events.stream
            continuation = events.continuation
        }

        func record(_ action: Action) {
            actions.append(action)
            continuation.yield(action)
        }

        func reset() {
            actions.removeAll()
        }
    }

    func testMarkdownThemeUsesTransparentPageAndOverlayTintsForTranslucentBackgrounds() throws {
        let theme = MarkdownWebTheme.resolve(
            backgroundColor: NSColor(
                srgbRed: 0.10,
                green: 0.12,
                blue: 0.14,
                alpha: 0.42
            )
        )

        XCTAssertTrue(theme.isDark)
        XCTAssertEqual(theme.background, "transparent")
        XCTAssertEqual(Self.cssRGBAComponents(theme.mutedBackground)?.red, 255)
        XCTAssertEqual(Self.cssRGBAComponents(theme.mutedBackground)?.green, 255)
        XCTAssertEqual(Self.cssRGBAComponents(theme.mutedBackground)?.blue, 255)
        XCTAssertEqual(Self.cssRGBAComponents(theme.neutralMutedBackground)?.red, 255)
        XCTAssertGreaterThan(
            try XCTUnwrap(Self.cssRGBAComponents(theme.neutralMutedBackground)?.alpha),
            try XCTUnwrap(Self.cssRGBAComponents(theme.mutedBackground)?.alpha)
        )
        XCTAssertFalse(theme.mutedBackground.contains("0.420"))
        XCTAssertFalse(theme.neutralMutedBackground.contains("0.420"))
    }

    func testMarkdownThemeOverlayFallsBackToFullOverlayWhenContrastIsUnreachable() {
        let base = NSColor(srgbRed: 0.2, green: 0.24, blue: 0.28, alpha: 0.4)
        let overlay = base.markdownThemeOverlay(targetContrast: 21, of: base)

        XCTAssertEqual(overlay.alphaComponent, 1, accuracy: 0.0001)
    }

    func testMarkdownFontSizeSettingsClampAndPageZoom() {
        XCTAssertEqual(MarkdownFontSizeSettings.clamp(5), MarkdownFontSizeSettings.minimumPointSize)
        XCTAssertEqual(MarkdownFontSizeSettings.clamp(1000), MarkdownFontSizeSettings.maximumPointSize)
        XCTAssertEqual(MarkdownFontSizeSettings.clamp(20), 20)

        // pageZoom = pointSize / baseRenderPointSize (15px body).
        XCTAssertEqual(MarkdownFontSizeSettings.pageZoom(forPointSize: 15), 1.0, accuracy: 0.0001)
        XCTAssertEqual(MarkdownFontSizeSettings.pageZoom(forPointSize: 30), 2.0, accuracy: 0.0001)
        // Out-of-range sizes clamp before converting to a zoom factor.
        XCTAssertEqual(
            MarkdownFontSizeSettings.pageZoom(forPointSize: 4),
            CGFloat(MarkdownFontSizeSettings.minimumPointSize / MarkdownFontSizeSettings.baseRenderPointSize),
            accuracy: 0.0001
        )
    }

    func testMarkdownFontSizeSettingsResolvedDefaultHonorsDefaults() throws {
        let suiteName = "cmux.markdownFontSizeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Unset -> baseline default.
        XCTAssertEqual(MarkdownFontSizeSettings.resolvedDefault(defaults: defaults), MarkdownFontSizeSettings.defaultPointSize)

        // In-range override is honored.
        defaults.set(22, forKey: MarkdownFontSizeSettings.key)
        XCTAssertEqual(MarkdownFontSizeSettings.resolvedDefault(defaults: defaults), 22)

        // Out-of-range override is clamped.
        defaults.set(500, forKey: MarkdownFontSizeSettings.key)
        XCTAssertEqual(MarkdownFontSizeSettings.resolvedDefault(defaults: defaults), MarkdownFontSizeSettings.maximumPointSize)
    }

    func testMarkdownFontFamilyNormalizesDefaultsAndEscapesCSSValue() throws {
        let suiteName = "cmux.markdownFontFamilyTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(MarkdownFontFamily.resolvedDefault(defaults: defaults), MarkdownFontFamily.systemDefault)
        XCTAssertNil(MarkdownFontFamily.cssValue(for: ""))

        MarkdownFontFamily.setDefault("  Avenir Next  \n", defaults: defaults)
        XCTAssertEqual(MarkdownFontFamily.resolvedDefault(defaults: defaults), "Avenir Next")
        XCTAssertEqual(MarkdownFontFamily.cssValue(for: #"Quote " Test \ Family"#), #""Quote \" Test \\ Family""#)

        MarkdownFontFamily.setDefault(" \n ", defaults: defaults)
        XCTAssertNil(defaults.object(forKey: MarkdownFontFamily.key))
    }

    func testMarkdownMaxWidthSettingsClampAndResolvedDefault() throws {
        XCTAssertEqual(MarkdownMaxWidthSettings.clamp(200), MarkdownMaxWidthSettings.minimumCSSPixels)
        XCTAssertEqual(MarkdownMaxWidthSettings.clamp(4000), MarkdownMaxWidthSettings.maximumCSSPixels)
        XCTAssertEqual(MarkdownMaxWidthSettings.clamp(980), 980)

        let suiteName = "cmux.markdownMaxWidthTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(MarkdownMaxWidthSettings.resolvedDefault(defaults: defaults), MarkdownMaxWidthSettings.defaultCSSPixels)

        MarkdownMaxWidthSettings.setDefault(1220, defaults: defaults)
        XCTAssertEqual(MarkdownMaxWidthSettings.resolvedDefault(defaults: defaults), 1220)

        defaults.set(10000, forKey: MarkdownMaxWidthSettings.key)
        XCTAssertEqual(MarkdownMaxWidthSettings.resolvedDefault(defaults: defaults), MarkdownMaxWidthSettings.maximumCSSPixels)

        MarkdownMaxWidthSettings.resetDefault(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: MarkdownMaxWidthSettings.key))
    }

    func testMarkdownPanelZoomStepsClampAndReset() throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-zoom-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let fileURL = directoryURL.appendingPathComponent("README.md")
        try "# hello".write(to: fileURL, atomically: true, encoding: .utf8)
        defer { try? fileManager.removeItem(at: directoryURL) }

        // Pin the persisted default to a non-boundary value so the reset
        // assertions below don't depend on (or mutate) the developer's settings.
        let defaultsKey = MarkdownFontSizeSettings.key
        let savedDefault = UserDefaults.standard.object(forKey: defaultsKey)
        UserDefaults.standard.set(20, forKey: defaultsKey)
        defer {
            if let savedDefault {
                UserDefaults.standard.set(savedDefault, forKey: defaultsKey)
            } else {
                UserDefaults.standard.removeObject(forKey: defaultsKey)
            }
        }

        let panel = MarkdownPanel(workspaceId: UUID(), filePath: fileURL.path, fontSize: 15)
        defer { panel.close() }

        XCTAssertEqual(panel.fontSize, 15)

        // Each step changes by exactly one point and reports the change.
        XCTAssertTrue(panel.zoomOut())
        XCTAssertEqual(panel.fontSize, 15 - MarkdownFontSizeSettings.stepPointSize)
        XCTAssertTrue(panel.zoomIn())
        XCTAssertEqual(panel.fontSize, 15)

        // Zooming out clamps at the minimum and then reports no change.
        var guardCount = 0
        while panel.zoomOut() { guardCount += 1; XCTAssertLessThan(guardCount, 1000) }
        XCTAssertEqual(panel.fontSize, MarkdownFontSizeSettings.minimumPointSize)
        XCTAssertFalse(panel.zoomOut())

        // Reset returns to the configured default (seeded to 20 above) and
        // reports the change.
        XCTAssertTrue(panel.resetZoom())
        XCTAssertEqual(panel.fontSize, 20)
        XCTAssertFalse(panel.resetZoom())
    }

    func testMarkdownPanelTypographyResetsToConfiguredDefaults() throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-typography-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let fileURL = directoryURL.appendingPathComponent("README.md")
        try "# hello".write(to: fileURL, atomically: true, encoding: .utf8)
        defer { try? fileManager.removeItem(at: directoryURL) }

        let savedSize = UserDefaults.standard.object(forKey: MarkdownFontSizeSettings.key)
        let savedFamily = UserDefaults.standard.object(forKey: MarkdownFontFamily.key)
        UserDefaults.standard.set(19, forKey: MarkdownFontSizeSettings.key)
        UserDefaults.standard.set("Avenir Next", forKey: MarkdownFontFamily.key)
        defer {
            if let savedSize {
                UserDefaults.standard.set(savedSize, forKey: MarkdownFontSizeSettings.key)
            } else {
                UserDefaults.standard.removeObject(forKey: MarkdownFontSizeSettings.key)
            }
            if let savedFamily {
                UserDefaults.standard.set(savedFamily, forKey: MarkdownFontFamily.key)
            } else {
                UserDefaults.standard.removeObject(forKey: MarkdownFontFamily.key)
            }
        }

        let panel = MarkdownPanel(workspaceId: UUID(), filePath: fileURL.path, fontSize: 15)
        defer { panel.close() }

        XCTAssertEqual(panel.fontFamily, "Avenir Next")
        XCTAssertTrue(panel.setFontFamily("  Menlo  \n"))
        XCTAssertEqual(panel.fontFamily, "Menlo")
        panel.resetTypography()
        XCTAssertEqual(panel.fontSize, 19)
        XCTAssertEqual(panel.fontFamily, "Avenir Next")
    }

    func testMarkdownPanelFindLifecycle() throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-find-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        let fileURL = directoryURL.appendingPathComponent("README.md")
        try "# hello needle".write(to: fileURL, atomically: true, encoding: .utf8)
        defer { try? fileManager.removeItem(at: directoryURL) }

        let panel = MarkdownPanel(workspaceId: UUID(), filePath: fileURL.path)
        defer { panel.close() }

        XCTAssertNil(panel.searchState)

        panel.startFind()
        let firstState = try XCTUnwrap(panel.searchState)
        firstState.needle = "needle"
        let generationAfterStart = panel.searchFocusRequestGeneration
        XCTAssertTrue(panel.canApplySearchFocusRequest(generationAfterStart))

        // A second Cmd+F refocuses the existing bar instead of replacing it.
        panel.startFind()
        XCTAssertTrue(panel.searchState === firstState)
        XCTAssertFalse(panel.canApplySearchFocusRequest(generationAfterStart))

        // Hiding clears the bar and invalidates pending focus requests.
        panel.hideFind()
        XCTAssertNil(panel.searchState)
        XCTAssertFalse(panel.canApplySearchFocusRequest(panel.searchFocusRequestGeneration))

        // Reopening recovers the last needle so Cmd+F resumes the search.
        panel.startFind()
        XCTAssertEqual(panel.searchState?.needle, "needle")

        // The find bar belongs to the preview surface: switching to text
        // mode closes it, and Cmd+F in text mode is left to the editor's
        // native find panel.
        panel.setDisplayMode(.text)
        XCTAssertNil(panel.searchState)
        panel.startFind()
        XCTAssertNil(panel.searchState)

        panel.setDisplayMode(.preview)
        panel.startFind()
        XCTAssertNotNil(panel.searchState)
    }

    func testFileOpenRoutesMarkdownFilesToPreviewMarkdownPanel() throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-file-open-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer {
            TerminalController.shared.setActiveTabManager(nil)
            try? fileManager.removeItem(at: directoryURL)
        }

        let fileURL = directoryURL.appendingPathComponent("README.md")
        try "# Title\n\nBody.\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true, eagerLoadTerminal: false)
        let pane = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        TerminalController.shared.setActiveTabManager(manager)

        let result = TerminalController.shared.v2FileOpen(params: [
            "paths": [fileURL.path],
            "workspace_id": workspace.id.uuidString,
            "pane_id": pane.id.uuidString,
            "focus": false
        ])

        guard case .ok(let rawPayload) = result,
              let payload = rawPayload as? [String: Any],
              let openedPanelIdString = payload["surface_id"] as? String,
              let openedPanelId = UUID(uuidString: openedPanelIdString) else {
            XCTFail("Expected file.open to succeed for markdown, got \(result)")
            return
        }

        let panel = try XCTUnwrap(workspace.markdownPanel(for: openedPanelId))
        XCTAssertEqual(panel.filePath, fileURL.path)
        XCTAssertEqual(panel.displayMode, .preview)
        XCTAssertNil(workspace.filePreviewPanel(for: openedPanelId))
        XCTAssertEqual(payload["panel_type"] as? String, PanelType.markdown.rawValue)
        XCTAssertEqual(payload["display_mode"] as? String, MarkdownPanelDisplayMode.preview.rawValue)
    }

    func testExternalFileOpenRoutesMarkdownFilesToPreviewMarkdownPanel() throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-external-open-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: directoryURL)
        }

        let fileURL = directoryURL.appendingPathComponent("README.md")
        try "# Title\n\nBody.\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let previousShared = AppDelegate.shared
        let appDelegate = AppDelegate()
        defer {
            AppDelegate.shared = previousShared
        }

        let manager = TabManager()
        let workspace = manager.addWorkspace(
            workingDirectory: directoryURL.path,
            select: true,
            eagerLoadTerminal: false
        )
        defer {
            TerminalController.shared.setActiveTabManager(nil)
            for panel in workspace.panels.values {
                panel.close()
            }
        }
        TerminalController.shared.setActiveTabManager(manager)

#if DEBUG
        appDelegate.registerMainWindowContextForTesting(tabManager: manager)
#else
        XCTFail("registerMainWindowContextForTesting is only available in DEBUG")
        return
#endif

        XCTAssertTrue(
            appDelegate.openFilePreviewInPreferredMainWindow(
                filePath: fileURL.path,
                debugSource: "unit-test"
            )
        )

        let markdownPanels = workspace.panels.values.compactMap { $0 as? MarkdownPanel }
        XCTAssertEqual(markdownPanels.count, 1)
        let originalMarkdownPanel = try XCTUnwrap(markdownPanels.first)
        let originalMarkdownPanelID = ObjectIdentifier(originalMarkdownPanel)
        XCTAssertEqual(originalMarkdownPanel.filePath, fileURL.path)
        XCTAssertEqual(originalMarkdownPanel.displayMode, .preview)
        XCTAssertTrue(workspace.panels.values.compactMap { $0 as? FilePreviewPanel }.isEmpty)

        XCTAssertTrue(
            appDelegate.openFilePreviewInPreferredMainWindow(
                filePath: fileURL.path,
                debugSource: "unit-test-reopen"
            )
        )
        let reopenedMarkdownPanels = workspace.panels.values.compactMap { $0 as? MarkdownPanel }
        XCTAssertEqual(reopenedMarkdownPanels.count, 1)
        XCTAssertTrue(reopenedMarkdownPanels.contains { ObjectIdentifier($0) == originalMarkdownPanelID })
    }

    func testBrowserLinkToLocalMarkdownFileOpensMarkdownTab() async throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-browser-markdown-link-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directoryURL) }

        let noteURL = directoryURL.appendingPathComponent("note.md")
        try "# Note\n".write(to: noteURL, atomically: true, encoding: .utf8)
        let hashNoteURL = directoryURL.appendingPathComponent("note#draft.md")
        try "# Draft\n".write(to: hashNoteURL, atomically: true, encoding: .utf8)
        let pageURL = directoryURL.appendingPathComponent("index.html")
        try """
        <a id="same-tab" href="note.md">note</a>
        <a id="new-tab" href="note.md" target="_blank">note</a>
        <a id="hash-note" href="note%23draft.md">hash note</a>
        <a id="subframe" href="note.md" target="preview">subframe</a>
        <iframe name="preview" onload="window.__subframeLoads = (window.__subframeLoads || 0) + 1"></iframe>
        """.write(to: pageURL, atomically: true, encoding: .utf8)

        let routeKey = AppCatalogSection().openMarkdownInCmuxViewer.userDefaultsKey
        let previousRoute = UserDefaults.standard.object(forKey: routeKey)
        UserDefaults.standard.set(true, forKey: routeKey)
        defer { UserDefaults.standard.set(previousRoute, forKey: routeKey) }

        let appDelegate = try XCTUnwrap(AppDelegate.shared)
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true, eagerLoadTerminal: false)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            for panel in workspace.panels.values {
                panel.close()
            }
        }
        let paneId = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        let browser = try XCTUnwrap(workspace.newBrowserSurface(inPane: paneId, url: pageURL, focus: true))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = browser.webView
        window.orderFrontRegardless()
        defer { window.close() }

        func waitUntil(_ condition: () -> Bool) async throws -> Bool {
            let deadline = Date().addingTimeInterval(10)
            while !condition(), Date() < deadline {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            return condition()
        }
        let pageLoaded = try await waitUntil {
            browser.webView.url?.standardizedFileURL == pageURL.standardizedFileURL && !browser.webView.isLoading
        }
        XCTAssertTrue(pageLoaded, "index.html should load in the browser")

        // The user's plain click, target="_blank" click and Cmd-click, and the
        // context menu's Open Link in New Tab, each open note.md in a Markdown
        // tab and leave index.html in the browser.
        let noteTabs = { workspace.panels.values.compactMap { $0 as? MarkdownPanel }.filter { $0.filePath == noteURL.path } }
        let clicks = [
            "document.getElementById('same-tab').click()",
            "document.getElementById('new-tab').click()",
            "document.getElementById('same-tab').dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, metaKey: true }))",
        ]
        for (index, click) in clicks.enumerated() {
            _ = try await evaluateJavaScript(click, in: browser.webView, describedAs: click)
            let opened = try await waitUntil { noteTabs().count == index + 1 }
            XCTAssertTrue(opened, "\(click) should open note.md in a Markdown tab")
        }
        browser.openContextMenuLinkInNewTab(url: noteURL)
        XCTAssertEqual(noteTabs().count, clicks.count + 1, "Open Link in New Tab should open note.md in a Markdown tab")
        XCTAssertEqual(browser.webView.url?.standardizedFileURL, pageURL.standardizedFileURL)
        XCTAssertEqual(workspace.panels.values.compactMap { $0 as? BrowserPanel }.count, 1)

        // A Markdown filename containing '#' (linked percent-encoded as %23)
        // must still open in MarkdownPanel rather than FilePreviewPanel.
        let hashNoteTabs = { workspace.panels.values.compactMap { $0 as? MarkdownPanel }.filter { $0.filePath == hashNoteURL.path } }
        _ = try await evaluateJavaScript(
            "document.getElementById('hash-note').click()",
            in: browser.webView,
            describedAs: "click hash-note link"
        )
        let openedHashNote = try await waitUntil { hashNoteTabs().count == 1 }
        XCTAssertTrue(openedHashNote, "note%23draft.md should open in a MarkdownPanel")
        XCTAssertTrue(workspace.panels.values.compactMap { $0 as? FilePreviewPanel }.isEmpty)

        // A context-menu action from a non-local iframe embedded in a file-backed
        // page must not open a local Markdown tab.
        browser.openContextMenuLinkInNewTab(url: noteURL, sourceIsLocalFile: false)
        XCTAssertEqual(noteTabs().count, clicks.count + 1, "Non-local iframe context menu should not open a Markdown tab")

        // A link targeting a subframe stays in that subframe instead of opening
        // another Markdown tab.
        _ = try await evaluateJavaScript(
            "window.__subframeLoads = 0; document.getElementById('subframe').click()",
            in: browser.webView,
            describedAs: "click subframe link"
        )
        let subframeDeadline = Date().addingTimeInterval(10)
        var subframeLoaded = false
        while Date() < subframeDeadline {
            if let loads = try await evaluateJavaScript(
                "window.__subframeLoads || 0",
                in: browser.webView,
                describedAs: "read subframe loads"
            ) as? NSNumber, loads.intValue >= 1 {
                subframeLoaded = true
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(subframeLoaded, "Subframe-targeted link should load in the subframe")
        XCTAssertEqual(noteTabs().count, clicks.count + 1)
        XCTAssertEqual(browser.webView.url?.standardizedFileURL, pageURL.standardizedFileURL)

        // Non-local file hosts must not open in the Markdown viewer.
        var remoteHostComponents = URLComponents(url: noteURL, resolvingAgainstBaseURL: false)
        remoteHostComponents?.host = "remote.example"
        let remoteHostFileURL = try XCTUnwrap(remoteHostComponents?.url)
        XCTAssertFalse(browser.openLinkInMarkdownViewer(url: remoteHostFileURL))

        // A page that clicks the link on its own, with no user gesture, still
        // loads note.md in the browser instead of opening another tab.
        let autoClickURL = directoryURL.appendingPathComponent("auto-click.html")
        try #"<a id="link" href="note.md">note</a><script>document.getElementById("link").click()</script>"#
            .write(to: autoClickURL, atomically: true, encoding: .utf8)
        browser.webView.loadFileURL(autoClickURL, allowingReadAccessTo: directoryURL)
        let loadedInBrowser = try await waitUntil { browser.webView.url?.standardizedFileURL == noteURL.standardizedFileURL }
        XCTAssertTrue(loadedInBrowser, "The page's own click should load note.md in the browser")
        XCTAssertEqual(noteTabs().count, clicks.count + 1)

        // Turning app.openMarkdownInCmuxViewer off lets clicked links load in
        // the browser instead of opening a Markdown tab.
        browser.webView.loadFileURL(pageURL, allowingReadAccessTo: directoryURL)
        let reloadedPage = try await waitUntil {
            browser.webView.url?.standardizedFileURL == pageURL.standardizedFileURL && !browser.webView.isLoading
        }
        XCTAssertTrue(reloadedPage, "index.html should reload before testing disabled route")
        UserDefaults.standard.set(false, forKey: routeKey)
        _ = try await evaluateJavaScript(
            "document.getElementById('same-tab').click()",
            in: browser.webView,
            describedAs: "click same-tab with Markdown route disabled"
        )
        let loadedWithRouteOff = try await waitUntil {
            browser.webView.url?.standardizedFileURL == noteURL.standardizedFileURL
        }
        XCTAssertTrue(loadedWithRouteOff, "Disabled Markdown route should load note.md in the browser")
        XCTAssertEqual(noteTabs().count, clicks.count + 1)
        UserDefaults.standard.set(true, forKey: routeKey)

        // A web origin must not route file:// links into the Markdown viewer.
        let remoteBaseURL = try XCTUnwrap(URL(string: "https://example.com/"))
        browser.webView.loadHTMLString("<a id=\"remote\" href=\"\(noteURL.absoluteString)\">note</a>", baseURL: remoteBaseURL)
        let remoteLoaded = try await waitUntil {
            browser.webView.url?.host == "example.com" && !browser.webView.isLoading
        }
        XCTAssertTrue(remoteLoaded, "Remote HTML fixture should load")
        browser.openContextMenuLinkInNewTab(url: noteURL)
        XCTAssertEqual(noteTabs().count, clicks.count + 1, "Context menu on a web origin should not open a local Markdown tab")
    }

    func testOpenMarkdownPanelReloadsWhenFileChangesOnDisk() async throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-panel-tests-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directoryURL) }

        let fileURL = directoryURL.appendingPathComponent("live.md")
        let originalContent = "# Original\n\nBody before save.\n"
        let updatedContent = "# Updated\n\nBody after external save.\n"
        try originalContent.write(to: fileURL, atomically: true, encoding: .utf8)

        let panel = MarkdownPanel(workspaceId: UUID(), filePath: fileURL.path)
        defer { panel.close() }
        if let initialLoad = panel.loadTextContent() {
            await initialLoad.value
        }

        XCTAssertEqual(panel.content, originalContent)
        XCTAssertFalse(panel.isFileUnavailable)

        let reloaded = expectation(description: "markdown file change reloaded")
        // An atomic write is a rename, so the watcher can re-read and republish the
        // same content more than once. Over-fulfilling a one-shot expectation raises
        // XCTest's API-violation exception while this test is suspended in
        // `fulfillment(of:)`, which kills the test host instead of failing the test.
        reloaded.assertForOverFulfill = false
        let cancellable = panel.$content.dropFirst().sink { content in
            if content == updatedContent {
                reloaded.fulfill()
            }
        }
        defer { cancellable.cancel() }

        try updatedContent.write(to: fileURL, atomically: true, encoding: .utf8)

        await fulfillment(of: [reloaded], timeout: 3)
        XCTAssertEqual(panel.content, updatedContent)
        XCTAssertEqual(panel.textContent, updatedContent)
        XCTAssertFalse(panel.isDirty)
    }

    func testMarkdownRendererSessionReusesCoordinatorAcrossViewRecreation() {
        let session = MarkdownRendererSession()
        let panelId = UUID()
        let workspaceId = UUID()
        let filePath = FileManager.default.temporaryDirectory
            .appendingPathComponent("stable-renderer.md")
            .path
        let theme = MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor)

        let firstRenderer = MarkdownWebRenderer(
            markdown: "# Existing\n",
            theme: theme,
            backgroundColor: .windowBackgroundColor,
            isVisibleInUI: true,
            panelId: panelId,
            workspaceId: workspaceId,
            filePath: filePath,
            fontSize: 15,
            fontFamily: MarkdownFontFamily.systemDefault,
            maxContentWidth: MarkdownMaxWidthSettings.defaultCSSPixels,
            session: session,
            onRequestPanelFocus: {}
        )
        let firstCoordinator = firstRenderer.makeCoordinator()

        let recreatedRenderer = MarkdownWebRenderer(
            markdown: "# Existing\n",
            theme: theme,
            backgroundColor: .windowBackgroundColor,
            isVisibleInUI: true,
            panelId: panelId,
            workspaceId: workspaceId,
            filePath: filePath,
            fontSize: 15,
            fontFamily: MarkdownFontFamily.systemDefault,
            maxContentWidth: MarkdownMaxWidthSettings.defaultCSSPixels,
            session: session,
            onRequestPanelFocus: {}
        )
        let recreatedCoordinator = recreatedRenderer.makeCoordinator()

        XCTAssertTrue(
            firstCoordinator === recreatedCoordinator,
            "Markdown renderer should keep its coordinator across SwiftUI view recreation so existing previews do not reload and blink during drops."
        )
    }

    func testMarkdownRendererDismantleKeepsPointerHandlerForReusedWebView() {
        let coordinator = MarkdownWebRenderer.Coordinator()
        let reusedWebView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        coordinator.webView = reusedWebView

        var reusedPointerDownCount = 0
        reusedWebView.onPointerDown = {
            reusedPointerDownCount += 1
        }

        MarkdownWebRenderer.dismantleNSView(reusedWebView, coordinator: coordinator)
        reusedWebView.onPointerDown?()

        XCTAssertEqual(
            reusedPointerDownCount,
            1,
            "SwiftUI teardown for an old renderer wrapper must not clear the pointer handler on the reused markdown web view."
        )

        let discardedWebView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        var discardedPointerDownCount = 0
        discardedWebView.onPointerDown = {
            discardedPointerDownCount += 1
        }

        MarkdownWebRenderer.dismantleNSView(discardedWebView, coordinator: coordinator)
        discardedWebView.onPointerDown?()

        XCTAssertEqual(discardedPointerDownCount, 0)
    }

    func testMarkdownWebViewReattachDoesNotRefreshInsideHostCallback() async {
        var isActuallyVisible = true
        let recorder = RenderingActionRecorder()
        var events = recorder.stream.makeAsyncIterator()
        var reentryCount = 0
        let coordinator = MarkdownWebRenderingCoordinator(
            initialBoundsSize: CGSize(width: 640, height: 360),
            isActuallyVisible: { isActuallyVisible },
            applyAction: recorder.record,
            onReenterWindow: { reentryCount += 1 }
        )

        // Establish the attached state, then model Bonsplit's remove/add
        // transition before the deferred action gets a chance to run.
        coordinator.viewDidMoveToWindow(isAttached: true)
        _ = await events.next()
        recorder.reset()
        isActuallyVisible = false
        coordinator.viewDidMoveToWindow(isAttached: false)
        isActuallyVisible = true
        coordinator.viewDidMoveToWindow(isAttached: true)

        XCTAssertTrue(
            recorder.actions.isEmpty,
            "A markdown viewer re-entry must not flush WebKit while the host layout callback is active"
        )

        // The repair still has to happen once the originating callback has
        // returned. A MainActor yield is the production scheduling boundary;
        // no wall-clock delay is needed.
        _ = await events.next()
        XCTAssertEqual(recorder.actions.count, 1)
        XCTAssertEqual(
            recorder.actions.first,
            .refresh(reason: "viewDidMoveToWindow.visible", forceLifecycleRefresh: true)
        )
        XCTAssertEqual(reentryCount, 2, "The initial attach and reattach each complete once")
    }

    func testMarkdownWebViewResizeRefreshCoalescesOutsideLayoutCallback() async {
        let recorder = RenderingActionRecorder()
        var events = recorder.stream.makeAsyncIterator()
        let coordinator = MarkdownWebRenderingCoordinator(
            initialBoundsSize: CGSize(width: 640, height: 360),
            isActuallyVisible: { true },
            applyAction: recorder.record
        )
        coordinator.viewDidMoveToWindow(isAttached: true)
        _ = await events.next()
        recorder.reset()
        // Both changes are smaller than the old half-point tolerance. Each is
        // still real divider geometry and must leave a deferred repair queued.
        coordinator.layoutDidChange(to: CGSize(width: 639.75, height: 359.75))
        coordinator.layoutDidChange(to: CGSize(width: 639.5, height: 359.5))

        XCTAssertTrue(
            recorder.actions.isEmpty,
            "A markdown resize must not flush WebKit synchronously from AppKit layout"
        )

        _ = await events.next()
        XCTAssertEqual(recorder.actions.count, 1)
        XCTAssertEqual(
            recorder.actions.first,
            .refresh(reason: "boundsChanged", forceLifecycleRefresh: false),
            "Repeated geometry callbacks should coalesce into one deferred repaint"
        )
    }

    func testMarkdownWebViewVisibilityRevealRepairsAfterHiddenTabLifecycle() async {
        let recorder = RenderingActionRecorder()
        var events = recorder.stream.makeAsyncIterator()
        var isActuallyVisible = true
        let visibilityGateReached = expectation(description: "hidden reveal reaches visibility gate")
        visibilityGateReached.assertForOverFulfill = false
        var didObserveHiddenVisibilityGate = false
        let coordinator = MarkdownWebRenderingCoordinator(
            initialBoundsSize: CGSize(width: 640, height: 360),
            isActuallyVisible: {
                if !isActuallyVisible, !didObserveHiddenVisibilityGate {
                    didObserveHiddenVisibilityGate = true
                    visibilityGateReached.fulfill()
                }
                return isActuallyVisible
            },
            applyAction: recorder.record
        )
        coordinator.viewDidMoveToWindow(isAttached: true)
        _ = await events.next()
        recorder.reset()
        coordinator.setVisibleInUI(false)
        _ = await events.next()
        XCTAssertEqual(recorder.actions, [.hide(reason: "visibility.hidden")])

        recorder.reset()
        isActuallyVisible = false
        coordinator.setVisibleInUI(true)
        XCTAssertTrue(recorder.actions.isEmpty, "A visibility reveal must cross the deferred boundary")
        await fulfillment(of: [visibilityGateReached], timeout: 1)
        XCTAssertTrue(
            didObserveHiddenVisibilityGate,
            "A hidden reveal must wait for the actual AppKit visibility boundary"
        )
        XCTAssertTrue(recorder.actions.isEmpty, "A hidden reveal must not paint while its ancestor is hidden")

        isActuallyVisible = true
        coordinator.viewDidMoveToWindow(isAttached: true)
        XCTAssertTrue(recorder.actions.isEmpty, "The visibility retry remains deferred")
        _ = await events.next()
        XCTAssertEqual(
            recorder.actions,
            [.refresh(reason: "viewDidMoveToWindow.visible", forceLifecycleRefresh: true)],
            "A revealed markdown tab must receive a repaint pass"
        )
    }

    func testMarkdownRenderingCoordinatorRetriesWhenVisibilitySettles() async {
        var isActuallyVisible = false
        let recorder = RenderingActionRecorder()
        var events = recorder.stream.makeAsyncIterator()
        let visibilityGateReached = expectation(description: "visibility settle reaches visibility gate")
        visibilityGateReached.assertForOverFulfill = false
        var didObserveHiddenVisibilityGate = false
        let coordinator = MarkdownWebRenderingCoordinator(
            initialBoundsSize: CGSize(width: 640, height: 360),
            isActuallyVisible: {
                if !isActuallyVisible, !didObserveHiddenVisibilityGate {
                    didObserveHiddenVisibilityGate = true
                    visibilityGateReached.fulfill()
                }
                return isActuallyVisible
            },
            applyAction: recorder.record
        )

        coordinator.viewDidMoveToWindow(isAttached: true)
        // Await the scheduler's actual visibility gate rather than guessing
        // how many executor turns its queued task needs.
        await fulfillment(of: [visibilityGateReached], timeout: 1)
        XCTAssertTrue(recorder.actions.isEmpty, "A hidden ancestor must defer the first paint")

        // SwiftUI can call updateNSView with the same visible value after the
        // ancestor becomes visible. That callback must retry pending work.
        isActuallyVisible = true
        coordinator.setVisibleInUI(true)
        XCTAssertTrue(recorder.actions.isEmpty, "The visibility retry remains deferred")
        _ = await events.next()
        XCTAssertEqual(
            recorder.actions,
            [.refresh(reason: "visibility.visible", forceLifecycleRefresh: true)]
        )
    }

    func testMarkdownRendererKeepsRecoveryBudgetAfterShellReload() {
        let coordinator = MarkdownWebRenderer.Coordinator()
        let webView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let theme = MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor)
        coordinator.webView = webView
        defer { coordinator.close() }

        coordinator.loadShell(theme: theme, initialMarkdown: "# Existing\n")
        coordinator.webViewWebContentProcessDidTerminate(webView)

        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 1)
        XCTAssertTrue(coordinator.isShellLoadingForTesting)

        coordinator.webView(webView, didFinish: nil)

        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 1)
        XCTAssertFalse(coordinator.isShellLoadingForTesting)
    }

    func testMarkdownRendererRestartsShellWhenContentChangesAfterRecoveryBudgetExhausted() {
        let coordinator = MarkdownWebRenderer.Coordinator()
        let webView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let theme = MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor)
        coordinator.webView = webView
        defer { coordinator.close() }

        coordinator.loadShell(theme: theme, initialMarkdown: "# Existing\n")
        for _ in 0...2 {
            coordinator.webViewWebContentProcessDidTerminate(webView)
        }

        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 2)
        XCTAssertFalse(coordinator.isShellLoadingForTesting)

        coordinator.update(markdown: "# Replacement\n", theme: theme)

        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 0)
        XCTAssertTrue(coordinator.isShellLoadingForTesting)
    }

    func testMarkdownRendererCapsRecoveryWhenPayloadCrashesAfterShellFinish() {
        let coordinator = MarkdownWebRenderer.Coordinator()
        let webView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let theme = MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor)
        coordinator.webView = webView
        defer { coordinator.close() }

        coordinator.loadShell(theme: theme, initialMarkdown: "# Existing\n")

        for expectedAttempt in 1...2 {
            coordinator.webViewWebContentProcessDidTerminate(webView)
            XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, expectedAttempt)
            XCTAssertTrue(coordinator.isShellLoadingForTesting)

            coordinator.webView(webView, didFinish: nil)
            XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, expectedAttempt)
        }

        coordinator.webViewWebContentProcessDidTerminate(webView)

        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 2)
        XCTAssertFalse(coordinator.isShellLoadingForTesting)

        coordinator.update(markdown: "# Existing\n", theme: theme)

        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 2)
        XCTAssertFalse(coordinator.isShellLoadingForTesting)
    }

    func testMarkdownRendererReentersWindowReloadsShellAfterRecoveryBudgetExhausted() {
        let coordinator = MarkdownWebRenderer.Coordinator()
        let webView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let theme = MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor)
        coordinator.webView = webView
        defer { coordinator.close() }

        // Document was healthy when the pane was dragged out of its column.
        coordinator.loadShell(theme: theme, initialMarkdown: "# Existing\n")
        coordinator.webView(webView, didFinish: nil)
        coordinator.handleViewLeftWindow()

        // While detached, WebKit reclaimed the WebContent process and the
        // in-place recovery budget was exhausted, leaving the panel blank.
        for _ in 0...2 {
            coordinator.webViewWebContentProcessDidTerminate(webView)
        }
        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 2)
        XCTAssertFalse(coordinator.isShellLoadingForTesting)

        // Re-parenting the pane back into a window must recover the blank
        // panel: reset the recovery budget and reload the shell.
        coordinator.handleViewReenteredWindow()

        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 0)
        XCTAssertTrue(coordinator.isShellLoadingForTesting)
    }

    func testMarkdownRendererReentersWindowKeepsLoadedShell() {
        let coordinator = MarkdownWebRenderer.Coordinator()
        let webView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let theme = MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor)
        coordinator.webView = webView
        defer { coordinator.close() }

        // A still-loaded shell (WebContent process alive, just unpainted) must
        // not be torn down and reloaded when the view re-enters a window.
        coordinator.loadShell(theme: theme, initialMarkdown: "# Existing\n")
        // Consume part of the per-payload crash-recovery budget, then finish a
        // successful reload so the shell is loaded again.
        coordinator.webViewWebContentProcessDidTerminate(webView)
        coordinator.webView(webView, didFinish: nil)
        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 1)
        XCTAssertFalse(coordinator.isShellLoadingForTesting)

        coordinator.handleViewLeftWindow()
        coordinator.handleViewReenteredWindow()

        // Re-entry on a loaded shell must not reload it, and must preserve the
        // per-payload crash budget so reparent/layout churn can't grant a
        // crashing payload extra recovery cycles.
        XCTAssertFalse(coordinator.isShellLoadingForTesting)
        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 1)
    }

    func testMarkdownRendererReentersWindowDoesNotReviveCrashLoopingPayload() {
        let coordinator = MarkdownWebRenderer.Coordinator()
        let webView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let theme = MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor)
        coordinator.webView = webView
        defer { coordinator.close() }

        // A payload that keeps crashing WebContent *while attached* exhausts
        // the recovery budget and is intentionally left blank by the crash-loop
        // guard — the shell was never healthy when detached.
        coordinator.loadShell(theme: theme, initialMarkdown: "# Crashy\n")
        for _ in 0...2 {
            coordinator.webViewWebContentProcessDidTerminate(webView)
        }
        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 2)
        XCTAssertFalse(coordinator.isShellLoadingForTesting)

        // Dragging the pane (detach while already blank) then re-entering must
        // NOT grant the crashing payload a fresh budget or reload it.
        coordinator.handleViewLeftWindow()
        coordinator.handleViewReenteredWindow()

        XCTAssertEqual(coordinator.webContentProcessRecoveryAttemptsForTesting, 2)
        XCTAssertFalse(coordinator.isShellLoadingForTesting)
    }

    func testMarkdownRendererNavigationFailureUnblocksFutureShellReload() {
        let coordinator = MarkdownWebRenderer.Coordinator()
        let webView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let theme = MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor)
        coordinator.webView = webView
        defer { coordinator.close() }

        coordinator.loadShell(theme: theme, initialMarkdown: "# Existing\n")
        XCTAssertTrue(coordinator.isShellLoadingForTesting)

        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotLoadFromNetwork)
        coordinator.webView(webView, didFail: nil, withError: error)

        XCTAssertFalse(coordinator.isShellLoadingForTesting)

        coordinator.update(markdown: "# Replacement\n", theme: theme)

        XCTAssertTrue(coordinator.isShellLoadingForTesting)
    }

    func testMarkdownRendererNavigationFailureReloadsSameContentUpdate() {
        let coordinator = MarkdownWebRenderer.Coordinator()
        let webView = MarkdownWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let theme = MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor)
        coordinator.webView = webView
        defer { coordinator.close() }

        coordinator.loadShell(theme: theme, initialMarkdown: "# Existing\n")
        coordinator.webView(webView, didFinish: nil)
        XCTAssertFalse(coordinator.isShellLoadingForTesting)

        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotLoadFromNetwork)
        coordinator.loadShell(theme: theme, initialMarkdown: "# Existing\n")
        coordinator.webView(webView, didFail: nil, withError: error)

        XCTAssertFalse(coordinator.isShellLoadingForTesting)

        coordinator.update(markdown: "# Existing\n", theme: theme)

        XCTAssertTrue(coordinator.isShellLoadingForTesting)
    }

    func testMarkdownRenderKeepsVisibleHeadingPositionAfterContentUpdate() async throws {
        let frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        let webView = WKWebView(frame: frame, configuration: WKWebViewConfiguration())
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.orderFrontRegardless()
        defer {
            webView.navigationDelegate = nil
            window.close()
        }

        let loaded = expectation(description: "markdown shell loaded")
        let loadDelegate = MarkdownShellLoadDelegate(expectation: loaded)
        webView.navigationDelegate = loadDelegate
        webView.loadHTMLString(
            MarkdownViewerAssets.shared.shellHTML(isDark: true),
            baseURL: FileManager.default.temporaryDirectory.appendingPathComponent("scroll.md")
        )
        try await awaitMarkdownShellLoad(loaded, delegate: loadDelegate)

        try await renderMarkdown(scrollSmokeMarkdown(extraBeforeSection20: false), in: webView)
        let before = try await evaluateScrollSnapshot(
            """
            (function() {
              var scroller = document.scrollingElement || document.documentElement;
              var heading = document.getElementById('section-20');
              document.documentElement.style.scrollBehavior = 'auto';
              window.scrollTo(0, heading.offsetTop - 48);
              return {
                top: heading.getBoundingClientRect().top,
                y: window.scrollY || scroller.scrollTop,
                max: scroller.scrollHeight - scroller.clientHeight
              };
            })();
            """,
            in: webView
        )

        XCTAssertGreaterThan(before["max"] ?? 0, 1_000)

        try await renderMarkdown(scrollSmokeMarkdown(extraBeforeSection20: true), in: webView)
        let after = try await evaluateScrollSnapshot(
            """
            (function() {
              var scroller = document.scrollingElement || document.documentElement;
              var heading = document.getElementById('section-20');
              return {
                top: heading.getBoundingClientRect().top,
                y: window.scrollY || scroller.scrollTop,
                max: scroller.scrollHeight - scroller.clientHeight
              };
            })();
            """,
            in: webView
        )

        XCTAssertGreaterThan(after["max"] ?? 0, before["max"] ?? 0)
        XCTAssertEqual(after["top"] ?? .greatestFiniteMagnitude, before["top"] ?? 0, accuracy: 6)
    }

    func testMarkdownRenderHandlesLocalImageSources() async throws {
        let fileManager = FileManager.default
        let rootURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-image-\(UUID().uuidString)", isDirectory: true)
        let directoryURL = rootURL.appendingPathComponent("docs", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: rootURL) }

        let imageURL = directoryURL.appendingPathComponent("pixel.png")
        let outsideImageURL = rootURL.appendingPathComponent("outside.png")
        let markdownURL = directoryURL.appendingPathComponent("image.md")
        try Self.onePixelPNG.write(to: imageURL)
        try Self.onePixelPNG.write(to: outsideImageURL)
        try """
        ![Local pixel](pixel.png)
        ![Traversal pixel](../outside.png)
        ![Explicit file pixel](\(outsideImageURL.absoluteString))
        ![Root absolute pixel](\(outsideImageURL.path))
        """.write(to: markdownURL, atomically: true, encoding: .utf8)

        let frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        let configuration = WKWebViewConfiguration()
        let coordinator = MarkdownWebRenderer.Coordinator()
        coordinator.filePath = markdownURL.path
        configuration.setURLSchemeHandler(coordinator, forURLScheme: MarkdownWebRenderer.localImageURLScheme)
        let webView = MarkdownWebView(frame: frame, configuration: configuration)
        coordinator.webView = webView
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.orderFrontRegardless()
        defer {
            webView.navigationDelegate = nil
            coordinator.webView = nil
            window.close()
        }

        let loaded = expectation(description: "markdown shell loaded")
        let loadDelegate = MarkdownShellLoadDelegate(expectation: loaded)
        webView.navigationDelegate = loadDelegate
        webView.loadHTMLString(
            MarkdownViewerAssets.shared.shellHTML(isDark: true),
            baseURL: markdownURL
        )
        try await awaitMarkdownShellLoad(loaded, delegate: loadDelegate)
        defer { coordinator.cancelLocalImageLoads() }

        try await renderMarkdown(
            """
            ![Local pixel](pixel.png)
            ![Traversal pixel](../outside.png)
            ![Explicit file pixel](\(outsideImageURL.absoluteString))
            ![Root absolute pixel](\(outsideImageURL.path))
            """,
            in: webView
        )
        let images = try await waitForMarkdownImages(expectedCount: 4, in: webView)
        func image(alt: String) throws -> [String: Any] {
            try XCTUnwrap(images.first { $0["alt"] as? String == alt })
        }

        let localImage = try image(alt: "Local pixel")
        XCTAssertEqual(localImage["complete"] as? Bool, true)
        XCTAssertGreaterThan(try XCTUnwrap(localImage["naturalWidth"] as? Int), 0)
        XCTAssertGreaterThan(try XCTUnwrap(localImage["naturalHeight"] as? Int), 0)
        XCTAssertTrue((localImage["currentSrc"] as? String ?? "").hasPrefix("cmux-local-image://"))

        let traversalImage = try image(alt: "Traversal pixel")
        XCTAssertEqual(traversalImage["complete"] as? Bool, true)
        XCTAssertEqual(traversalImage["naturalWidth"] as? Int, 0)
        XCTAssertEqual(traversalImage["naturalHeight"] as? Int, 0)
        XCTAssertTrue((traversalImage["currentSrc"] as? String ?? "").hasPrefix("cmux-local-image://"))

        let explicitFileImage = try image(alt: "Explicit file pixel")
        XCTAssertEqual(explicitFileImage["src"] as? String, "")
        XCTAssertEqual(explicitFileImage["currentSrc"] as? String, "")

        let rootAbsoluteImage = try image(alt: "Root absolute pixel")
        XCTAssertEqual(rootAbsoluteImage["src"] as? String, "")
        XCTAssertEqual(rootAbsoluteImage["currentSrc"] as? String, "")
    }

    func testMarkdownRenderLoadsLocalSVGImage() async throws {
        let fileManager = FileManager.default
        let rootURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-svg-\(UUID().uuidString)", isDirectory: true)
        let directoryURL = rootURL.appendingPathComponent("docs", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: rootURL) }

        let markdownURL = directoryURL.appendingPathComponent("image.md")
        try Self.smallSVG.write(to: directoryURL.appendingPathComponent("diagram.svg"))
        try Self.smallSVG.write(to: directoryURL.appendingPathComponent("UPPER.SVG"))
        try Self.smallSVG.write(to: rootURL.appendingPathComponent("outside.svg"))
        let markdown = """
        ![Local diagram](diagram.svg)
        ![Uppercase diagram](UPPER.SVG)
        ![Traversal diagram](../outside.svg)
        """
        try markdown.write(to: markdownURL, atomically: true, encoding: .utf8)

        let frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        let configuration = WKWebViewConfiguration()
        let coordinator = MarkdownWebRenderer.Coordinator()
        coordinator.filePath = markdownURL.path
        configuration.setURLSchemeHandler(coordinator, forURLScheme: MarkdownWebRenderer.localImageURLScheme)
        let webView = MarkdownWebView(frame: frame, configuration: configuration)
        coordinator.webView = webView
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.orderFrontRegardless()
        defer {
            webView.navigationDelegate = nil
            coordinator.webView = nil
            window.close()
        }

        let loaded = expectation(description: "markdown shell loaded")
        let loadDelegate = MarkdownShellLoadDelegate(expectation: loaded)
        webView.navigationDelegate = loadDelegate
        webView.loadHTMLString(
            MarkdownViewerAssets.shared.shellHTML(isDark: true),
            baseURL: markdownURL
        )
        try await awaitMarkdownShellLoad(loaded, delegate: loadDelegate)
        defer { coordinator.cancelLocalImageLoads() }

        try await renderMarkdown(markdown, in: webView)
        let images = try await waitForMarkdownImages(expectedCount: 3, in: webView)
        func image(alt: String) throws -> [String: Any] {
            try XCTUnwrap(images.first { $0["alt"] as? String == alt })
        }

        for alt in ["Local diagram", "Uppercase diagram"] {
            let localImage = try image(alt: alt)
            XCTAssertEqual(localImage["naturalWidth"] as? Int, 40, alt)
            XCTAssertEqual(localImage["naturalHeight"] as? Int, 20, alt)
            XCTAssertTrue((localImage["currentSrc"] as? String ?? "").hasPrefix("cmux-local-image://"), alt)
        }

        let traversalImage = try image(alt: "Traversal diagram")
        XCTAssertEqual(traversalImage["naturalWidth"] as? Int, 0)
        XCTAssertEqual(traversalImage["naturalHeight"] as? Int, 0)
    }

    func testMarkdownLocalImageHandlerServesSVGAsSVG() async throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-svg-handler-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directoryURL) }

        let imageURL = directoryURL.appendingPathComponent("diagram.svg")
        try Self.smallSVG.write(to: imageURL)

        var components = URLComponents()
        components.scheme = MarkdownWebRenderer.localImageURLScheme
        components.host = "image"
        components.queryItems = [URLQueryItem(name: "url", value: imageURL.absoluteString)]
        let localImageURL = try XCTUnwrap(components.url)

        let coordinator = MarkdownWebRenderer.Coordinator()
        coordinator.filePath = directoryURL.appendingPathComponent("image.md").path
        defer { coordinator.cancelImageLoads() }

        let finished = expectation(description: "local SVG request finished")
        let task = MarkdownURLSchemeTaskSpy(
            request: URLRequest(url: localImageURL),
            finishedExpectation: finished
        )
        coordinator.webView(WKWebView(frame: .zero), start: task)

        await fulfillment(of: [finished], timeout: 2)
        let snapshot = task.snapshot()
        XCTAssertEqual(snapshot.responses.count, 1)
        XCTAssertEqual(snapshot.responses.first?.mimeType, "image/svg+xml")
        XCTAssertEqual(snapshot.data, Self.smallSVG)
        XCTAssertTrue(snapshot.didFinish)
        XCTAssertNil(snapshot.error)
    }

    func testMarkdownPanelRefreshReloadsChangedLocalImage() async throws {
        let fileManager = FileManager.default
        let directoryURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-image-refresh-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: directoryURL) }

        let imageURL = directoryURL.appendingPathComponent("plot.png")
        let markdownURL = directoryURL.appendingPathComponent("report.md")
        try Self.pngData(pixelsWide: 1, pixelsHigh: 1).write(to: imageURL)
        try "![Plot](plot.png)\n".write(to: markdownURL, atomically: true, encoding: .utf8)

        let panel = MarkdownPanel(workspaceId: UUID(), filePath: markdownURL.path)
        defer { panel.close() }
        await panel.loadTextContent()?.value

        // Mount the panel's own coordinator the way MarkdownWebRenderer does, so
        // Refresh goes through the real render push and image scheme handler.
        let coordinator = panel.rendererSession.coordinator(
            panelId: panel.id,
            workspaceId: panel.workspaceId,
            filePath: panel.filePath
        )
        let frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        let configuration = WKWebViewConfiguration()
        configuration.setURLSchemeHandler(coordinator, forURLScheme: MarkdownWebRenderer.localImageURLScheme)
        let webView = MarkdownWebView(frame: frame, configuration: configuration)
        webView.navigationDelegate = coordinator
        coordinator.webView = webView
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.orderFrontRegardless()
        defer { window.close() }

        // Give the shell the same 10 s budget as the other WebKit tests, so a
        // slow first load fails here instead of looking like a stale image.
        let rendered = expectation(description: "markdown shell loaded and rendered report.md")
        let panelHandler = coordinator.onMarkdownRendered
        coordinator.onMarkdownRendered = {
            panelHandler?()
            rendered.fulfill()
        }
        coordinator.loadShell(
            theme: MarkdownWebTheme.resolve(backgroundColor: .windowBackgroundColor),
            initialMarkdown: panel.content
        )
        await fulfillment(of: [rendered], timeout: 10)
        coordinator.onMarkdownRendered = panelHandler
        let original = try await waitForMarkdownImage(in: webView)
        XCTAssertEqual(original["naturalWidth"] as? Int, 1)

        // Overwrite the image the way a plotting script would. The Markdown
        // text does not change, so only Refresh can pick up the new image.
        try Self.pngData(pixelsWide: 2, pixelsHigh: 2).write(to: imageURL)
        await panel.reloadFromDisk().value

        let deadline = Date().addingTimeInterval(3)
        var refreshedWidth = original["naturalWidth"] as? Int
        while refreshedWidth != 2, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
            refreshedWidth = try await waitForMarkdownImage(in: webView)["naturalWidth"] as? Int
        }
        XCTAssertEqual(refreshedWidth, 2, "Refresh should show the image as it is on disk now")
    }

    func testMarkdownRenderDeniesLocalImageWhenMarkdownPathIsMissing() async throws {
        let fileManager = FileManager.default
        let rootURL = fileManager.temporaryDirectory
            .appendingPathComponent("cmux-markdown-missing-path-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: rootURL) }

        let imageURL = rootURL.appendingPathComponent("outside.png")
        try Self.onePixelPNG.write(to: imageURL)

        var components = URLComponents()
        components.scheme = MarkdownWebRenderer.localImageURLScheme
        components.host = "image"
        components.queryItems = [URLQueryItem(name: "url", value: imageURL.absoluteString)]
        let localImageURL = try XCTUnwrap(components.url)

        let coordinator = MarkdownWebRenderer.Coordinator()
        defer { coordinator.cancelImageLoads() }

        let finished = expectation(description: "local image request finished")
        let task = MarkdownURLSchemeTaskSpy(
            request: URLRequest(url: localImageURL),
            finishedExpectation: finished
        )
        coordinator.webView(WKWebView(frame: .zero), start: task)

        await fulfillment(of: [finished], timeout: 2)
        let snapshot = task.snapshot()
        XCTAssertEqual(snapshot.responses.count, 1)
        XCTAssertEqual(snapshot.responses.first?.mimeType, "image/png")
        XCTAssertEqual(snapshot.data, Data())
        XCTAssertTrue(snapshot.didFinish)
        XCTAssertNil(snapshot.error)
    }

    func testMarkdownRenderLoadsSafeDataImage() async throws {
        let markdownURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-markdown-data-image-\(UUID().uuidString).md")

        let frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        let webView = WKWebView(frame: frame, configuration: WKWebViewConfiguration())
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.orderFrontRegardless()
        defer {
            webView.navigationDelegate = nil
            window.close()
        }

        let loaded = expectation(description: "markdown shell loaded")
        let loadDelegate = MarkdownShellLoadDelegate(expectation: loaded)
        webView.navigationDelegate = loadDelegate
        webView.loadHTMLString(
            MarkdownViewerAssets.shared.shellHTML(isDark: true),
            baseURL: markdownURL
        )
        try await awaitMarkdownShellLoad(loaded, delegate: loadDelegate)

        try await renderMarkdown("![Inline pixel](\(Self.onePixelPNGDataURI))\n", in: webView)
        let image = try await waitForMarkdownImage(in: webView)

        XCTAssertEqual(image["found"] as? Bool, true)
        XCTAssertEqual(image["complete"] as? Bool, true)
        XCTAssertGreaterThan(try XCTUnwrap(image["naturalWidth"] as? Int), 0)
        XCTAssertGreaterThan(try XCTUnwrap(image["naturalHeight"] as? Int), 0)
        XCTAssertTrue((image["src"] as? String ?? "").hasPrefix("data:image/png;base64,"))
    }

    func testMarkdownRenderLoadsSVGDataImage() async throws {
        let markdownURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-markdown-svg-data-image-\(UUID().uuidString).md")

        let frame = NSRect(x: 0, y: 0, width: 320, height: 240)
        let webView = WKWebView(frame: frame, configuration: WKWebViewConfiguration())
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.orderFrontRegardless()
        defer {
            webView.navigationDelegate = nil
            window.close()
        }

        let loaded = expectation(description: "markdown shell loaded")
        let loadDelegate = MarkdownShellLoadDelegate(expectation: loaded)
        webView.navigationDelegate = loadDelegate
        webView.loadHTMLString(
            MarkdownViewerAssets.shared.shellHTML(isDark: true),
            baseURL: markdownURL
        )
        try await awaitMarkdownShellLoad(loaded, delegate: loadDelegate)

        let dataURI = "data:image/svg+xml;base64,\(Self.smallSVG.base64EncodedString())"
        try await renderMarkdown("![Inline diagram](\(dataURI))\n", in: webView)
        let image = try await waitForMarkdownImage(in: webView)

        XCTAssertEqual(image["found"] as? Bool, true)
        XCTAssertEqual(image["naturalWidth"] as? Int, 40)
        XCTAssertEqual(image["naturalHeight"] as? Int, 20)
        XCTAssertEqual(image["src"] as? String, dataURI)
    }

    func testMarkdownRenderBlocksRemoteImagesUntilUserAction() async throws {
        let markdownURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-markdown-remote-image-\(UUID().uuidString).md")

        let frame = NSRect(x: 0, y: 0, width: 420, height: 260)
        let configuration = WKWebViewConfiguration()
        let coordinator = MarkdownWebRenderer.Coordinator()
        let remoteImageHandler = MarkdownRemoteImageHoldingSchemeHandler()
        let bridge = MarkdownRecordingScriptMessageHandler()
        coordinator.filePath = markdownURL.path
        configuration.setURLSchemeHandler(coordinator, forURLScheme: MarkdownWebRenderer.localImageURLScheme)
        configuration.setURLSchemeHandler(remoteImageHandler, forURLScheme: MarkdownWebRenderer.remoteImageURLScheme)
        configuration.userContentController.add(bridge, name: "cmuxLib")
        let webView = MarkdownWebView(frame: frame, configuration: configuration)
        coordinator.webView = webView
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = webView
        window.orderFrontRegardless()
        defer {
            webView.navigationDelegate = nil
            coordinator.webView = nil
            coordinator.cancelImageLoads()
            remoteImageHandler.cancelOpenTasks()
            window.close()
        }

        let loaded = expectation(description: "markdown shell loaded")
        let loadDelegate = MarkdownShellLoadDelegate(expectation: loaded)
        webView.navigationDelegate = loadDelegate
        webView.loadHTMLString(
            MarkdownViewerAssets.shared.shellHTML(isDark: true),
            baseURL: markdownURL
        )
        try await awaitMarkdownShellLoad(loaded, delegate: loadDelegate)

        let expectedBlockedTitle = String(
            localized: "markdown.web.remoteImageBlocked",
            defaultValue: "Remote image blocked"
        )
        let expectedConsentMessage = String(
            localized: "markdown.web.remoteImageConsentMessage",
            defaultValue: "cmux will not contact this image URL until you load this image."
        )
        let expectedLoadButton = String(
            localized: "markdown.web.remoteImageLoadImage",
            defaultValue: "Load this image"
        )
        let expectedLoadingButton = String(
            localized: "markdown.web.remoteImageLoading",
            defaultValue: "Loading"
        )
        let expectedCopyURLButton = String(
            localized: "markdown.web.remoteImageCopyURL",
            defaultValue: "Copy image URL"
        )
        let expectedCopiedButton = String(
            localized: "markdown.web.remoteImageCopied",
            defaultValue: "Copied"
        )
        let expectedOpenURLButton = String(
            localized: "markdown.web.remoteImageOpenURL",
            defaultValue: "Open image URL"
        )
        let expectedHTTPSOnlyMessage = String(
            localized: "markdown.web.remoteImageHTTPSOnly",
            defaultValue: "Only HTTPS remote images can be loaded in the viewer."
        )
        let expectedNotAllowedMessage = String(
            localized: "markdown.web.remoteImageNotAllowed",
            defaultValue: "This remote image URL cannot be loaded in the viewer."
        )
        func expectedURLText(_ url: String) -> String {
            String(
                localized: "markdown.web.remoteImageURL",
                defaultValue: "Image URL: {url}"
            ).replacingOccurrences(of: "{url}", with: url)
        }

        try await renderMarkdown(
            """
            Inline markdown file marker: `README.md`

            ```
            README.md
            ```

            <style>body { background-image: url(https://images.example.com/style.png); }</style>

            <table background="https://images.example.com/background.png"><tr><td background="https://images.example.com/cell.png">legacy background</td></tr></table>

            <details><summary>Visible details summary</summary>Hidden details text</details>

            ![HTTPS remote](https://images.example.com/pixel.png)
            [![Linked remote](https://images.example.com/linked.png)](README.md)
            ![Duplicate linked remote](https://images.example.com/linked.png)
            ![HTTP remote](http://images.example.com/pixel.png)
            ![Localhost remote](https://localhost/pixel.png)
            ![Credential remote](https://user:pass@images.example.com/secret.png)
            <img alt="Expanded IPv6 mapped remote" src="https://[0:0:0:0:0:ffff:7f00:1]/image.png">
            <img alt="Spoofed internal" data-cmux-remote-src="https%3A%2F%2Fspoof.example%2Fpixel.png">
            """,
            in: webView
        )

        let before = try await remoteImageSnapshot(in: webView)
        let beforeImages = try XCTUnwrap(before["images"] as? [[String: Any]])
        let beforePlaceholders = try XCTUnwrap(before["placeholders"] as? [String])
        let beforeURLs = try XCTUnwrap(before["remoteImageURLs"] as? [String])
        let beforeButtons = try XCTUnwrap(before["buttons"] as? [String])
        let beforeCodeFiles = try XCTUnwrap(before["codeFiles"] as? [String])
        let beforeStyleCount = try XCTUnwrap(before["styleCount"] as? Int)
        let beforeBackgroundAttrCount = try XCTUnwrap(before["backgroundAttrCount"] as? Int)
        let beforeRenderedText = try XCTUnwrap(before["renderedText"] as? String)
        XCTAssertEqual(beforeImages.count, 8)
        XCTAssertEqual(beforePlaceholders.count, 7)
        XCTAssertEqual(beforeURLs.count, 7)
        XCTAssertTrue(beforeURLs.contains(expectedURLText("https://images.example.com/pixel.png")))
        XCTAssertEqual(beforeURLs.filter { $0 == expectedURLText("https://images.example.com/linked.png") }.count, 2)
        XCTAssertTrue(beforeURLs.contains(expectedURLText("http://images.example.com/pixel.png")))
        XCTAssertTrue(beforeURLs.contains(expectedURLText("https://localhost/pixel.png")))
        XCTAssertTrue(beforeURLs.contains(expectedURLText("https://user:pass@images.example.com/secret.png")))
        XCTAssertTrue(beforeURLs.contains(expectedURLText("https://[::ffff:7f00:1]/image.png")))
        XCTAssertEqual(beforeButtons.filter { $0 == expectedLoadButton }.count, 3)
        XCTAssertEqual(beforeButtons.filter { $0 == expectedCopyURLButton }.count, 7)
        XCTAssertEqual(beforeButtons.filter { $0 == expectedOpenURLButton }.count, 7)
        XCTAssertEqual(beforeCodeFiles, ["README.md"])
        XCTAssertEqual(beforeStyleCount, 0)
        XCTAssertEqual(beforeBackgroundAttrCount, 0)
        XCTAssertFalse(beforeRenderedText.contains(expectedBlockedTitle))
        XCTAssertFalse(beforeRenderedText.contains(expectedLoadButton))
        XCTAssertFalse(beforeRenderedText.contains(expectedCopyURLButton))
        XCTAssertFalse(beforeRenderedText.contains(expectedOpenURLButton))
        XCTAssertTrue(beforeRenderedText.contains("Visible details summary"))
        XCTAssertFalse(beforeRenderedText.contains("Hidden details text"))
        let remoteManagedImages = beforeImages.filter { !((($0["remoteSrc"] as? String) ?? "").isEmpty) }
        XCTAssertEqual(remoteManagedImages.count, 7)
        for image in remoteManagedImages {
            XCTAssertEqual(image["src"] as? String, "")
            XCTAssertEqual(image["currentSrc"] as? String, "")
            XCTAssertEqual(image["hidden"] as? Bool, true)
            XCTAssertNotNil(image["remoteSrc"] as? String)
        }
        let spoofedImage = try XCTUnwrap(beforeImages.first { $0["alt"] as? String == "Spoofed internal" })
        XCTAssertEqual(spoofedImage["remoteSrc"] as? String, "")
        XCTAssertEqual(spoofedImage["hidden"] as? Bool, false)
        XCTAssertTrue(beforePlaceholders.contains { $0.contains(expectedConsentMessage) })
        XCTAssertTrue(beforePlaceholders.contains { $0.contains(expectedHTTPSOnlyMessage) })
        XCTAssertTrue(beforePlaceholders.contains { $0.contains(expectedNotAllowedMessage) })
        XCTAssertTrue(beforePlaceholders.contains { $0.contains("http://images.example.com/pixel.png") })
        let copiedHTTPImageURL = try await evaluateJavaScript(
            """
            (function() {
              window.__copiedRemoteImageURLs = [];
              Object.defineProperty(navigator, 'clipboard', {
                configurable: true,
                value: {
                  writeText: function(value) {
                    window.__copiedRemoteImageURLs.push(String(value));
                    return Promise.resolve();
                  }
                }
              });
              var img = document.querySelector('img[alt="HTTP remote"]');
              var id = img && img.getAttribute('data-cmux-remote-placeholder-id');
              var placeholder = id && document.querySelector('[data-cmux-remote-placeholder-for="' + id + '"]');
              var button = placeholder && placeholder.querySelectorAll('button')[0];
              if (button) { button.click(); }
              return window.__copiedRemoteImageURLs;
            })();
            """,
            in: webView,
            describedAs: "copy the blocked HTTP remote image URL"
        )
        let copiedHTTPImageURLs = try XCTUnwrap(copiedHTTPImageURL as? [String])
        XCTAssertEqual(copiedHTTPImageURLs, ["http://images.example.com/pixel.png"])
        // The button flips to "Copied" from the promise `writeText` returns, so
        // wait on that DOM transition rather than on a fixed delay.
        let copiedHTTPButton = try await waitForRemoteImageButtonCopied(
            alt: "HTTP remote",
            expectedText: expectedCopiedButton,
            in: webView
        )
        XCTAssertEqual(copiedHTTPButton["text"] as? String, expectedCopiedButton)
        XCTAssertEqual(copiedHTTPButton["copied"] as? String, "1")
        let restoredHTTPButton = try await waitForRemoteImageButtonRevert(
            alt: "HTTP remote",
            expectedText: expectedCopyURLButton,
            in: webView
        )
        XCTAssertEqual(restoredHTTPButton["text"] as? String, expectedCopyURLButton)
        XCTAssertNil(restoredHTTPButton["copied"] as? String)
        let openedHTTPImageURL = try await evaluateJavaScript(
            """
            (function() {
              var opened = [];
              window.open = function(url, target, features) {
                opened.push({ url: String(url), target: String(target || ''), features: String(features || '') });
                return null;
              };
              var img = document.querySelector('img[alt="HTTP remote"]');
              var id = img && img.getAttribute('data-cmux-remote-placeholder-id');
              var placeholder = id && document.querySelector('[data-cmux-remote-placeholder-for="' + id + '"]');
              var button = placeholder && placeholder.querySelectorAll('button')[1];
              if (button) { button.click(); }
              return opened;
            })();
            """,
            in: webView,
            describedAs: "open the blocked HTTP remote image URL"
        )
        // Opening goes through the host's URL validation, never window.open.
        let openedHTTPImageURLs = try XCTUnwrap(openedHTTPImageURL as? [[String: Any]])
        XCTAssertTrue(openedHTTPImageURLs.isEmpty)
        try await bridge.waitForMessage(
            action: "openRemoteImage",
            url: "http://images.example.com/pixel.png"
        )
        let linkedPlaceholderClickResult = try await evaluateJavaScript(
            """
            (function() {
              var img = document.querySelector('img[alt="Linked remote"]');
              var id = img && img.getAttribute('data-cmux-remote-placeholder-id');
              var placeholder = id && document.querySelector('[data-cmux-remote-placeholder-for="' + id + '"]');
              var target = placeholder && (placeholder.querySelector('strong') || placeholder);
              if (!target) { return null; }
              return target.dispatchEvent(new MouseEvent('click', {
                bubbles: true,
                cancelable: true
              }));
            })();
            """,
            in: webView,
            describedAs: "click the linked remote image placeholder"
        )
        let linkedPlaceholderClickAllowed = try XCTUnwrap(linkedPlaceholderClickResult as? Bool)
        XCTAssertFalse(linkedPlaceholderClickAllowed)
        let linkedPlaceholderInsideAnchor = try await evaluateJavaScript(
            """
            (function() {
              var img = document.querySelector('img[alt="Linked remote"]');
              var id = img && img.getAttribute('data-cmux-remote-placeholder-id');
              var placeholder = id && document.querySelector('[data-cmux-remote-placeholder-for="' + id + '"]');
              return !!(placeholder && placeholder.closest('a'));
            })();
            """,
            in: webView,
            describedAs: "check whether the linked remote image placeholder sits inside an anchor"
        )
        XCTAssertEqual(linkedPlaceholderInsideAnchor as? Bool, false)

        _ = try await evaluateJavaScript(
            """
            (function() {
              var img = document.querySelector('img[alt="Linked remote"]');
              var id = img && img.getAttribute('data-cmux-remote-placeholder-id');
              var placeholder = id && document.querySelector('[data-cmux-remote-placeholder-for="' + id + '"]');
              var button = placeholder && placeholder.querySelector('button');
              if (button) { button.click(); }
            })();
            """,
            in: webView,
            describedAs: "load the linked remote image"
        )
        // The page only asks; the host's exact-URL approval lets it load.
        try await bridge.waitForMessage(
            action: "approveRemoteImage",
            url: "https://images.example.com/linked.png"
        )
        let unapproved = try await remoteImageSnapshot(in: webView)
        let unapprovedImages = try XCTUnwrap(unapproved["images"] as? [[String: Any]])
        let unapprovedLinkedImage = try XCTUnwrap(unapprovedImages.first { $0["alt"] as? String == "Linked remote" })
        XCTAssertEqual(unapprovedLinkedImage["src"] as? String, "")
        _ = try await evaluateJavaScript(
            "window.__cmuxRemoteImageApproved('https://images.example.com/linked.png');",
            in: webView,
            describedAs: "deliver the host approval for the linked remote image"
        )
        let loading = try await remoteImageSnapshot(in: webView)
        let loadingImages = try XCTUnwrap(loading["images"] as? [[String: Any]])
        let loadingPlaceholders = try XCTUnwrap(loading["placeholders"] as? [String])
        let loadingButtons = try XCTUnwrap(loading["buttons"] as? [String])
        let loadingButtonStates = try XCTUnwrap(loading["buttonStates"] as? [[String: Any]])
        let loadingHTTPSImage = try XCTUnwrap(loadingImages.first { $0["alt"] as? String == "HTTPS remote" })
        let loadingLinkedImage = try XCTUnwrap(loadingImages.first { $0["alt"] as? String == "Linked remote" })
        let loadingDuplicateImage = try XCTUnwrap(loadingImages.first { $0["alt"] as? String == "Duplicate linked remote" })
        let loadingExpandedIPv6Image = try XCTUnwrap(loadingImages.first { $0["alt"] as? String == "Expanded IPv6 mapped remote" })
        XCTAssertEqual(loadingHTTPSImage["src"] as? String, "")
        XCTAssertEqual(loadingHTTPSImage["hidden"] as? Bool, true)
        XCTAssertTrue((loadingLinkedImage["src"] as? String ?? "").hasPrefix("cmux-remote-image://"))
        XCTAssertEqual(loadingLinkedImage["hidden"] as? Bool, true)
        XCTAssertTrue((loadingDuplicateImage["src"] as? String ?? "").hasPrefix("cmux-remote-image://"))
        XCTAssertEqual(loadingDuplicateImage["hidden"] as? Bool, true)
        XCTAssertEqual(loadingExpandedIPv6Image["src"] as? String, "")
        XCTAssertEqual(loadingExpandedIPv6Image["hidden"] as? Bool, true)
        XCTAssertEqual(loadingPlaceholders.count, 7)
        XCTAssertEqual(loadingButtons.filter { $0 == expectedLoadButton }.count, 1)
        XCTAssertEqual(loadingButtons.filter { $0 == expectedLoadingButton }.count, 2)
        XCTAssertEqual(loadingButtons.filter { $0 == expectedCopyURLButton }.count, 7)
        XCTAssertEqual(loadingButtons.filter { $0 == expectedOpenURLButton }.count, 7)
        let activeLoadingButtons = loadingButtonStates.filter { $0["loading"] as? String == "1" }
        XCTAssertEqual(activeLoadingButtons.count, 2)
        XCTAssertTrue(activeLoadingButtons.allSatisfy { $0["text"] as? String == expectedLoadingButton })
        XCTAssertTrue(activeLoadingButtons.allSatisfy { $0["disabled"] as? Bool == true })

        _ = try await evaluateJavaScript(
            """
            (function() {
              Array.prototype.slice.call(document.querySelectorAll('img[src^="cmux-remote-image://"]')).forEach(function(img) {
                img.dispatchEvent(new Event('load'));
              });
            })();
            """,
            in: webView,
            describedAs: "deliver load events to the approved remote images"
        )
        let after = try await remoteImageSnapshot(in: webView)
        let afterImages = try XCTUnwrap(after["images"] as? [[String: Any]])
        let afterPlaceholders = try XCTUnwrap(after["placeholders"] as? [String])
        let afterButtons = try XCTUnwrap(after["buttons"] as? [String])
        let httpsImage = try XCTUnwrap(afterImages.first { $0["alt"] as? String == "HTTPS remote" })
        let linkedImage = try XCTUnwrap(afterImages.first { $0["alt"] as? String == "Linked remote" })
        let duplicateImage = try XCTUnwrap(afterImages.first { $0["alt"] as? String == "Duplicate linked remote" })
        let httpImage = try XCTUnwrap(afterImages.first { $0["alt"] as? String == "HTTP remote" })
        let localhostImage = try XCTUnwrap(afterImages.first { $0["alt"] as? String == "Localhost remote" })
        let credentialImage = try XCTUnwrap(afterImages.first { $0["alt"] as? String == "Credential remote" })
        let expandedIPv6Image = try XCTUnwrap(afterImages.first { $0["alt"] as? String == "Expanded IPv6 mapped remote" })

        XCTAssertEqual(httpsImage["src"] as? String, "")
        XCTAssertEqual(httpsImage["hidden"] as? Bool, true)
        XCTAssertTrue((linkedImage["src"] as? String ?? "").hasPrefix("cmux-remote-image://"))
        XCTAssertEqual(linkedImage["hidden"] as? Bool, false)
        XCTAssertTrue((duplicateImage["src"] as? String ?? "").hasPrefix("cmux-remote-image://"))
        XCTAssertEqual(duplicateImage["hidden"] as? Bool, false)
        XCTAssertEqual(httpImage["src"] as? String, "")
        XCTAssertEqual(httpImage["hidden"] as? Bool, true)
        XCTAssertEqual(localhostImage["src"] as? String, "")
        XCTAssertEqual(localhostImage["hidden"] as? Bool, true)
        XCTAssertEqual(credentialImage["src"] as? String, "")
        XCTAssertEqual(credentialImage["hidden"] as? Bool, true)
        XCTAssertEqual(expandedIPv6Image["src"] as? String, "")
        XCTAssertEqual(expandedIPv6Image["hidden"] as? Bool, true)
        XCTAssertEqual(afterPlaceholders.count, 5)
        XCTAssertEqual(afterButtons.filter { $0 == expectedLoadButton }.count, 1)
        XCTAssertEqual(afterButtons.filter { $0 == expectedCopyURLButton }.count, 5)
        XCTAssertEqual(afterButtons.filter { $0 == expectedOpenURLButton }.count, 5)
        XCTAssertTrue(afterPlaceholders.contains { $0.contains(expectedHTTPSOnlyMessage) })
        XCTAssertTrue(afterPlaceholders.contains { $0.contains(expectedNotAllowedMessage) })

        try await renderMarkdown(
            "![Different same-host remote](https://images.example.com/auto.png)\n",
            in: webView
        )
        let differentSameHost = try await remoteImageSnapshot(in: webView)
        let differentSameHostImages = try XCTUnwrap(differentSameHost["images"] as? [[String: Any]])
        let differentSameHostPlaceholders = try XCTUnwrap(differentSameHost["placeholders"] as? [String])
        let differentSameHostButtons = try XCTUnwrap(differentSameHost["buttons"] as? [String])
        let differentSameHostImage = try XCTUnwrap(differentSameHostImages.first)
        XCTAssertEqual(differentSameHostImage["src"] as? String, "")
        XCTAssertEqual(differentSameHostImage["hidden"] as? Bool, true)
        XCTAssertEqual(differentSameHostPlaceholders.count, 1)
        XCTAssertEqual(differentSameHostButtons.filter { $0 == expectedLoadButton }.count, 1)
        XCTAssertEqual(differentSameHostButtons.filter { $0 == expectedCopyURLButton }.count, 1)
        XCTAssertEqual(differentSameHostButtons.filter { $0 == expectedOpenURLButton }.count, 1)

        try await renderMarkdown(
            "![Auto approved remote](https://images.example.com/linked.png)\n",
            in: webView
        )
        let autoLoading = try await remoteImageSnapshot(in: webView)
        let autoLoadingImages = try XCTUnwrap(autoLoading["images"] as? [[String: Any]])
        let autoLoadingPlaceholders = try XCTUnwrap(autoLoading["placeholders"] as? [String])
        let autoLoadingButtons = try XCTUnwrap(autoLoading["buttons"] as? [String])
        let autoLoadingButtonStates = try XCTUnwrap(autoLoading["buttonStates"] as? [[String: Any]])
        let autoLoadingImage = try XCTUnwrap(autoLoadingImages.first)
        XCTAssertTrue((autoLoadingImage["src"] as? String ?? "").hasPrefix("cmux-remote-image://"))
        XCTAssertEqual(autoLoadingImage["hidden"] as? Bool, true)
        XCTAssertEqual(autoLoadingPlaceholders.count, 1)
        XCTAssertEqual(autoLoadingButtons.filter { $0 == expectedLoadButton }.count, 0)
        XCTAssertEqual(autoLoadingButtons.filter { $0 == expectedLoadingButton }.count, 1)
        XCTAssertEqual(autoLoadingButtons.filter { $0 == expectedCopyURLButton }.count, 1)
        XCTAssertEqual(autoLoadingButtons.filter { $0 == expectedOpenURLButton }.count, 1)
        XCTAssertEqual(autoLoadingButtonStates.filter { $0["loading"] as? String == "1" }.count, 1)

        _ = try await evaluateJavaScript(
            """
            (function() {
              var img = document.querySelector('img[alt="Auto approved remote"]');
              if (img) { img.dispatchEvent(new Event('error')); }
            })();
            """,
            in: webView,
            describedAs: "deliver an error event to the auto-approved remote image"
        )
        let autoFailed = try await remoteImageSnapshot(in: webView)
        let autoFailedImages = try XCTUnwrap(autoFailed["images"] as? [[String: Any]])
        let autoFailedPlaceholders = try XCTUnwrap(autoFailed["placeholders"] as? [String])
        let autoFailedButtons = try XCTUnwrap(autoFailed["buttons"] as? [String])
        let autoFailedImage = try XCTUnwrap(autoFailedImages.first)
        XCTAssertEqual(autoFailedImage["src"] as? String, "")
        XCTAssertEqual(autoFailedImage["hidden"] as? Bool, true)
        XCTAssertEqual(autoFailedPlaceholders.count, 1)
        XCTAssertEqual(autoFailedButtons.filter { $0 == expectedLoadButton }.count, 1)
        XCTAssertEqual(autoFailedButtons.filter { $0 == expectedLoadingButton }.count, 0)
        XCTAssertEqual(autoFailedButtons.filter { $0 == expectedCopyURLButton }.count, 1)
        XCTAssertEqual(autoFailedButtons.filter { $0 == expectedOpenURLButton }.count, 1)
    }

    func testMarkdownRemoteImageSecurityRejectsUnsafeTargets() throws {
        func url(_ string: String) throws -> URL {
            try XCTUnwrap(URL(string: string))
        }

        XCTAssertTrue(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://example.com/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("http://example.com/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://user:pass@example.com/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://example.com:8443/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://localhost/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://127.0.0.1/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://10.0.0.2/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://172.16.0.1/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://192.168.1.1/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://169.254.169.254/latest/meta-data")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://[::1]/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://[fe80::1]/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://[fec0::1]/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://[fc00::1]/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isPotentiallySafeRemoteImageURL(
                try url("https://[::127.0.0.1]/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isSafeRemoteImageURL(
                try url("https://2130706433/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isSafeRemoteImageURL(
                try url("https://0x7f000001/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isSafeRemoteImageURL(
                try url("https://127.1/image.png")
            )
        )
        XCTAssertFalse(
            MarkdownRemoteImageSecurity().isSafeRemoteImageURL(
                try url("https://10.1/image.png")
            )
        )
        let pinnedTargets = MarkdownRemoteImageSecurity().pinnedFetchTargets(
            for: try url("https://1.1.1.1/image.png")
        )
        XCTAssertEqual(pinnedTargets.count, 1)
        XCTAssertEqual(pinnedTargets.first?.serverName, "1.1.1.1")
        let approvedHost = try XCTUnwrap(
            MarkdownRemoteImageSecurity().remoteImageConsentHost(
                for: try url("https://images.example.com/pixel.png")
            )
        )
        XCTAssertEqual(
            MarkdownRemoteImageSecurity().remoteImageConsentHost(
                for: try url("https://images.example.com/redirected.png")
            ),
            approvedHost
        )
        XCTAssertNotEqual(
            MarkdownRemoteImageSecurity().remoteImageConsentHost(
                for: try url("https://cdn.example.com/redirected.png")
            ),
            approvedHost
        )
        XCTAssertEqual(MarkdownRemoteImageSecurity().canonicalImageMIMEType("image/png"), "image/png")
        XCTAssertEqual(MarkdownRemoteImageSecurity().canonicalImageMIMEType("image/svg+xml"), "image/svg+xml")
        XCTAssertEqual(
            MarkdownRemoteImageSecurity().canonicalImageMIMEType("image/svg+xml;charset=utf-8"),
            "image/svg+xml"
        )
        let ipv6RequestBytes = try XCTUnwrap(
            MarkdownRemoteImageSecurity().requestBytes(
                for: try url("https://[2606:4700:4700::1111]/image.png"),
                host: "2606:4700:4700::1111"
            )
        )
        let ipv6Request = try XCTUnwrap(String(data: ipv6RequestBytes, encoding: .utf8))
        let acceptLine = try XCTUnwrap(
            ipv6Request.components(separatedBy: "\r\n").first { $0.hasPrefix("Accept: ") }
        )
        XCTAssertEqual(
            acceptLine,
            "Accept: image/png,image/jpeg,image/gif,image/webp,image/avif;q=0.9,image/svg+xml;q=0.9,*/*;q=0.1"
        )
        XCTAssertTrue(ipv6Request.contains("\r\nHost: [2606:4700:4700::1111]\r\n"))
    }

    func testMarkdownRemoteImageChunkedDecoderRejectsOversizedChunks() {
        XCTAssertEqual(
            MarkdownHTTPChunkedBodyDecoder().decode(
                Data("3\r\nabc\r\n0\r\n\r\n".utf8),
                maximumBytes: 8
            ),
            Data("abc".utf8)
        )
        XCTAssertNil(
            MarkdownHTTPChunkedBodyDecoder().decode(
                Data("9\r\nabcdefghi\r\n0\r\n\r\n".utf8),
                maximumBytes: 8
            )
        )
        XCTAssertNil(
            MarkdownHTTPChunkedBodyDecoder().decode(
                Data("7fffffffffffffff\r\n".utf8),
                maximumBytes: 8
            )
        )
    }

    /// Waits for the markdown shell's first navigation to reach a terminal
    /// outcome, reported by `WKNavigationDelegate` — the real signal, not a
    /// poll of `isLoading`.
    ///
    /// If no terminal callback arrives the shell is not usable, and every
    /// WebKit call the test makes next would wait on a reply that cannot come.
    /// Fail here, with the reason, rather than letting the test walk into a
    /// hang that costs the whole app host.
    private func awaitMarkdownShellLoad(
        _ loaded: XCTestExpectation,
        delegate: MarkdownShellLoadDelegate,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        await fulfillment(of: [loaded], timeout: timeout)
        guard delegate.didSettle else {
            let failure = MarkdownShellNeverLoaded(timeout: timeout)
            XCTFail(failure.failureMessage, file: file, line: line)
            throw failure
        }
        if let error = delegate.error {
            throw error
        }
    }

    /// Runs a WebKit call with a deadline that only bounds the failure path.
    ///
    /// `evaluateJavaScript` and `callAsyncJavaScript` resume their continuation
    /// from a reply message posted by the web content process. If that reply
    /// never comes — the web content process is gone, or the script awaits
    /// something this host never produces — the continuation is never resumed
    /// and there is nothing to cancel: the task is parked forever. XCTest then
    /// kills the whole app host at its five minute execution allowance, which
    /// restarts the shard and abandons every test that had not run yet, so one
    /// stuck await destroys the run (cmux#13178, cmux#13421).
    ///
    /// The awaited value is still the real completion signal and returns the
    /// instant the reply arrives; the deadline only decides how a missing reply
    /// is reported. A loud, immediate failure costs one test, a hung host costs
    /// the shard.
    private func awaitingWebKitReply(
        _ description: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line,
        operation: @escaping @MainActor () async throws -> Any?
    ) async throws -> Any? {
        let reply = MarkdownWebKitReply()

        Task { @MainActor in
            do {
                let value = try await operation()
                reply.settle(.success(value))
            } catch {
                reply.settle(.failure(error))
            }
        }
        let watchdog = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            reply.settle(.failure(MarkdownWebKitReplyMissing(what: description, timeout: timeout)))
        }

        await reply.wait()
        watchdog.cancel()

        // The operation task is deliberately not awaited here. A WebKit reply
        // that never arrives cannot be cancelled, so waiting for that task to
        // unwind would reproduce exactly the hang this guard exists to prevent.
        guard let result = reply.result else {
            let failure = MarkdownWebKitReplyMissing(what: description, timeout: timeout)
            XCTFail(failure.failureMessage, file: file, line: line)
            throw failure
        }
        switch result {
        case .success(let value):
            return value
        case .failure(let error):
            if let missing = error as? MarkdownWebKitReplyMissing {
                XCTFail(missing.failureMessage, file: file, line: line)
            }
            throw error
        }
    }

    private func evaluateJavaScript(
        _ script: String,
        in webView: WKWebView,
        describedAs description: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> Any? {
        try await awaitingWebKitReply(description, timeout: timeout, file: file, line: line) {
            try await webView.evaluateJavaScript(script)
        }
    }

    private func renderMarkdown(_ markdown: String, in webView: WKWebView) async throws {
        // `window.__cmuxRenderMarkdown` is the viewer's own render contract: it
        // parses the markdown, replaces `#content`, rewrites local and remote
        // image sources, post-processes special blocks and applies the
        // scroll-anchor restore, all before it returns. That synchronous return
        // is what `MarkdownWebRenderer.Coordinator.pushMarkdown` waits for
        // before it reports `onMarkdownRendered`, so it is the product's real
        // readiness signal and the right one for a test to wait on.
        //
        // Do not wait on `requestAnimationFrame` here. App-host tests run behind
        // XCTest's shielding window, where WebKit suspends the rendering update
        // and animation-frame callbacks never fire at all, so an awaited frame
        // is a gate this host can never open. The viewer's trailing restore
        // passes are refinements that now abandon themselves once the viewer has
        // moved (see `restoreMarkdownScrollState` in shell.html), so a later
        // scroll by this test can no longer be clobbered by a queued frame.
        _ = try await awaitingWebKitReply("render markdown into the viewer shell") {
            try await webView.callAsyncJavaScript(
                """
                window.__cmuxRenderMarkdown(markdown);
                return true;
                """,
                arguments: ["markdown": markdown],
                in: nil,
                contentWorld: .page
            )
        }
    }

    private func evaluateScrollSnapshot(_ script: String, in webView: WKWebView) async throws -> [String: Double] {
        let result = try await evaluateJavaScript(script, in: webView, describedAs: "read the viewer scroll snapshot")
        let raw = try XCTUnwrap(result as? [String: Any])
        var snapshot: [String: Double] = [:]
        for (key, value) in raw {
            if let number = value as? NSNumber {
                snapshot[key] = number.doubleValue
            }
        }
        return snapshot
    }

    private func waitForMarkdownImage(in webView: WKWebView) async throws -> [String: Any] {
        let images = try await waitForMarkdownImages(expectedCount: 1, in: webView)
        return try XCTUnwrap(images.first)
    }

    private func waitForMarkdownImages(expectedCount: Int, in webView: WKWebView) async throws -> [[String: Any]] {
        let deadline = Date().addingTimeInterval(3)
        var lastSnapshot: [[String: Any]] = []

        while Date() < deadline {
            let result = try await evaluateJavaScript(
                """
                (function() {
                  return Array.prototype.slice.call(document.querySelectorAll('img')).map(function(img) {
                    return {
                      found: true,
                      alt: img.getAttribute('alt') || '',
                      complete: !!img.complete,
                      naturalWidth: img.naturalWidth || 0,
                      naturalHeight: img.naturalHeight || 0,
                      src: img.getAttribute('src') || '',
                      currentSrc: img.currentSrc || '',
                      hidden: !!img.hidden,
                      remoteSrc: img.getAttribute('data-cmux-remote-src') || ''
                    };
                  });
                })();
                """,
                in: webView,
                describedAs: "read the rendered markdown images"
            )
            lastSnapshot = try XCTUnwrap(result as? [[String: Any]])
            if lastSnapshot.count == expectedCount,
               lastSnapshot.allSatisfy({ $0["complete"] as? Bool == true }) {
                return lastSnapshot
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }

        throw NSError(
            domain: "MarkdownPanelTests",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "Timed out waiting for markdown image to load. Last snapshot: \(lastSnapshot)"
            ]
        )
    }

    /// Waits for a remote-image placeholder button to reach a state.
    ///
    /// Both states this drives are produced asynchronously inside the viewer
    /// shell, in a separate WebKit process: "Copied" is set from the promise
    /// `navigator.clipboard.writeText` returns, and the revert back to "Copy
    /// image URL" comes from a JS `setTimeout`. Poll the real DOM transition
    /// rather than racing a fixed sleep against either. The deadline bounds only
    /// the failure path, so the wait returns the instant the state holds.
    private func waitForRemoteImageButtonState(
        alt: String,
        description: String,
        timeout: TimeInterval,
        in webView: WKWebView,
        until isSatisfied: ([String: Any]) -> Bool
    ) async throws -> [String: Any] {
        let deadline = Date().addingTimeInterval(timeout)
        var lastSnapshot: [String: Any] = [:]

        while Date() < deadline {
            let result = try await evaluateJavaScript(
                """
                (function() {
                  var img = document.querySelector('img[alt="\(alt)"]');
                  var id = img && img.getAttribute('data-cmux-remote-placeholder-id');
                  var placeholder = id && document.querySelector('[data-cmux-remote-placeholder-for="' + id + '"]');
                  var button = placeholder && placeholder.querySelectorAll('button')[0];
                  return {
                    text: button ? button.textContent : '',
                    copied: button ? button.getAttribute('data-copied') : ''
                  };
                })();
                """,
                in: webView,
                describedAs: "read the remote image button label"
            )
            lastSnapshot = try XCTUnwrap(result as? [String: Any])
            if isSatisfied(lastSnapshot) {
                return lastSnapshot
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        throw NSError(
            domain: "MarkdownPanelTests",
            code: 2,
            userInfo: [
                NSLocalizedDescriptionKey: "Timed out waiting for the \(alt) remote image button to \(description). Last snapshot: \(lastSnapshot)"
            ]
        )
    }

    private func waitForRemoteImageButtonCopied(
        alt: String,
        expectedText: String,
        in webView: WKWebView
    ) async throws -> [String: Any] {
        try await waitForRemoteImageButtonState(
            alt: alt,
            description: "show \(expectedText)",
            timeout: 8,
            in: webView
        ) { snapshot in
            snapshot["text"] as? String == expectedText && snapshot["copied"] as? String == "1"
        }
    }

    private func waitForRemoteImageButtonRevert(
        alt: String,
        expectedText: String,
        in webView: WKWebView
    ) async throws -> [String: Any] {
        try await waitForRemoteImageButtonState(
            alt: alt,
            description: "revert to \(expectedText)",
            timeout: 8,
            in: webView
        ) { snapshot in
            snapshot["text"] as? String == expectedText
                && (snapshot["copied"] == nil || snapshot["copied"] is NSNull)
        }
    }

    private func remoteImageSnapshot(in webView: WKWebView) async throws -> [String: Any] {
        let result = try await evaluateJavaScript(
            """
            (function() {
              return {
                images: Array.prototype.slice.call(document.querySelectorAll('img')).map(function(img) {
                  return {
                    alt: img.getAttribute('alt') || '',
                    src: img.getAttribute('src') || '',
                    currentSrc: img.currentSrc || '',
                    hidden: !!img.hidden,
                    remoteSrc: img.getAttribute('data-cmux-remote-src') || ''
                  };
                }),
                placeholders: Array.prototype.slice.call(document.querySelectorAll('.cmux-remote-image-placeholder')).map(function(el) {
                  return el.textContent || '';
                }),
                remoteImageURLs: Array.prototype.slice.call(document.querySelectorAll('.cmux-remote-image-url')).map(function(el) {
                  return el.textContent || '';
                }),
                buttons: Array.prototype.slice.call(document.querySelectorAll('.cmux-remote-image-placeholder button')).map(function(el) {
                  return el.textContent || '';
                }),
                buttonStates: Array.prototype.slice.call(document.querySelectorAll('.cmux-remote-image-placeholder button')).map(function(el) {
                  return {
                    text: el.textContent || '',
                    loading: el.getAttribute('data-loading') || '',
                    disabled: !!el.disabled
                  };
                }),
                codeFiles: Array.prototype.slice.call(document.querySelectorAll('code[data-cmux-file]')).map(function(el) {
                  return decodeURIComponent(el.getAttribute('data-cmux-file') || '');
                }),
                styleCount: document.getElementById('content').querySelectorAll('style').length,
                backgroundAttrCount: document.getElementById('content').querySelectorAll('[background]').length,
                renderedText: window.__cmuxRenderedText ? window.__cmuxRenderedText() : ''
              };
            })();
            """,
            in: webView,
            describedAs: "read the remote image snapshot"
        )
        return try XCTUnwrap(result as? [String: Any])
    }

    private func scrollSmokeMarkdown(extraBeforeSection20: Bool) -> String {
        var lines: [String] = ["# Scroll Smoke", ""]
        for section in 1...36 {
            if section == 20, extraBeforeSection20 {
                for line in 1...12 {
                    lines.append("Inserted external edit line \(line), above the visible heading.")
                }
                lines.append("")
            }

            lines.append("## Section \(section)")
            lines.append("")
            for paragraph in 1...5 {
                lines.append(
                    "Paragraph \(paragraph) for section \(section). This gives the renderer enough height to exercise scroll restoration after an external file edit."
                )
                lines.append("")
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func cssRGBAComponents(_ css: String) -> (red: Int, green: Int, blue: Int, alpha: Double)? {
        let pattern = #"rgba\((\d+), (\d+), (\d+), ([0-9.]+)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: css, range: NSRange(css.startIndex..., in: css)),
              match.numberOfRanges == 5 else {
            return nil
        }
        func string(at index: Int) -> String? {
            guard let range = Range(match.range(at: index), in: css) else { return nil }
            return String(css[range])
        }
        guard let red = string(at: 1).flatMap(Int.init),
              let green = string(at: 2).flatMap(Int.init),
              let blue = string(at: 3).flatMap(Int.init),
              let alpha = string(at: 4).flatMap(Double.init) else {
            return nil
        }
        return (red, green, blue, alpha)
    }

    private static let onePixelPNG: Data = {
        let image = NSImage(size: NSSize(width: 1, height: 1))
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(x: 0, y: 0, width: 1, height: 1).fill()
        image.unlockFocus()

        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else {
            fatalError("Unable to generate one-pixel PNG fixture")
        }
        return png
    }()

    /// A PNG of exactly `pixelsWide` by `pixelsHigh`, whatever the display's
    /// backing scale, so a test can tell two versions of an image apart.
    private static func pngData(pixelsWide: Int, pixelsHigh: Int) throws -> Data {
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        return try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
    }

    /// A 40 by 20 SVG.
    private static let smallSVG = Data(
        """
        <svg xmlns="http://www.w3.org/2000/svg" width="40" height="20">\
        <rect width="40" height="20" fill="teal"/>\
        </svg>
        """.utf8
    )

    private static let onePixelPNGDataURI = "data:image/png;base64,\(onePixelPNG.base64EncodedString())"
}

/// The markdown shell's first navigation never reached a terminal outcome.
private struct MarkdownShellNeverLoaded: LocalizedError {
    let timeout: TimeInterval

    var failureMessage: String {
        """
        The markdown viewer shell never became ready: WKNavigationDelegate \
        reported neither didFinish nor a navigation failure within \
        \(Int(timeout))s, so the web content process never loaded the shell. \
        Every WebKit call after this point would wait forever on a reply that \
        cannot arrive, so the test stops here instead of hanging the app host.
        """
    }

    var errorDescription: String? { failureMessage }
}

/// A WebKit reply that never arrived within the test's deadline.
private struct MarkdownWebKitReplyMissing: LocalizedError {
    let what: String
    let timeout: TimeInterval

    var failureMessage: String {
        """
        WebKit never replied to: \(what) (waited \(Int(timeout))s).
        The markdown shell never became ready: either the web content process is \
        gone, or the script is waiting for something this test host never \
        produces (app-host tests run behind XCTest's shielding window, where \
        WebKit suspends the rendering update, so requestAnimationFrame and \
        anything chained off it never fire). evaluateJavaScript and \
        callAsyncJavaScript resume only from a reply message, so this await \
        would otherwise never return and XCTest would kill the whole app host at \
        its 5 minute allowance, taking the rest of the shard with it.
        """
    }

    var errorDescription: String? { failureMessage }
}

/// One-shot gate that resumes on the first of a WebKit reply or a deadline.
@MainActor
private final class MarkdownWebKitReply {
    private(set) var result: Result<Any?, Error>?
    private var continuation: CheckedContinuation<Void, Never>?

    func settle(_ result: Result<Any?, Error>) {
        guard self.result == nil else { return }
        self.result = result
        continuation?.resume()
        continuation = nil
    }

    func wait() async {
        guard result == nil else { return }
        await withCheckedContinuation { continuation in
            if result == nil {
                self.continuation = continuation
            } else {
                continuation.resume()
            }
        }
    }
}

private final class MarkdownShellLoadDelegate: NSObject, WKNavigationDelegate {
    let expectation: XCTestExpectation
    var error: Error?
    private(set) var didSettle = false

    init(expectation: XCTestExpectation) {
        self.expectation = expectation
    }

    /// WebKit can report more than one terminal outcome for a single load (a
    /// provisional failure followed by a finish, for instance), so only the first
    /// one counts. Fulfilling the same one-shot expectation twice raises XCTest's
    /// API-violation exception from inside the callback, which takes the test host
    /// down instead of failing the test.
    private func settle(_ error: Error?) {
        guard !didSettle else { return }
        didSettle = true
        self.error = error
        expectation.fulfill()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        settle(nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        settle(error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        settle(error)
    }
}

private final class MarkdownURLSchemeTaskSpy: NSObject, WKURLSchemeTask {
    struct Snapshot {
        let responses: [URLResponse]
        let data: Data
        let didFinish: Bool
        let error: Error?
    }

    let request: URLRequest
    private let finishedExpectation: XCTestExpectation
    private let lock = NSLock()
    private var responses: [URLResponse] = []
    private var receivedData = Data()
    private var finished = false
    private var receivedError: Error?

    init(request: URLRequest, finishedExpectation: XCTestExpectation) {
        self.request = request
        self.finishedExpectation = finishedExpectation
    }

    func didReceive(_ response: URLResponse) {
        lock.lock()
        responses.append(response)
        lock.unlock()
    }

    func didReceive(_ data: Data) {
        lock.lock()
        receivedData.append(data)
        lock.unlock()
    }

    func didFinish() {
        lock.lock()
        finished = true
        lock.unlock()
        finishedExpectation.fulfill()
    }

    func didFailWithError(_ error: Error) {
        lock.lock()
        receivedError = error
        lock.unlock()
        finishedExpectation.fulfill()
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(
            responses: responses,
            data: receivedData,
            didFinish: finished,
            error: receivedError
        )
    }
}

@MainActor
private final class MarkdownRecordingScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private(set) var messages: [[String: String]] = []

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let body = message.body as? [String: Any] else { return }
        var record: [String: String] = [:]
        for (key, value) in body {
            record[key] = String(describing: value)
        }
        messages.append(record)
    }

    func waitForMessage(action: String, url: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !messages.contains(where: { $0["action"] == action && $0["url"] == url }) {
            guard ContinuousClock.now < deadline else {
                XCTFail("missing bridge message \(action) \(url)")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

private final class MarkdownRemoteImageHoldingSchemeHandler: NSObject, WKURLSchemeHandler {
    private var tasks: [ObjectIdentifier: WKURLSchemeTask] = [:]

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        tasks[ObjectIdentifier(urlSchemeTask as AnyObject)] = urlSchemeTask
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        tasks[ObjectIdentifier(urlSchemeTask as AnyObject)] = nil
    }

    func cancelOpenTasks() {
        let openTasks = Array(tasks.values)
        tasks.removeAll()
        let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled)
        for task in openTasks {
            task.didFailWithError(error)
        }
    }
}
