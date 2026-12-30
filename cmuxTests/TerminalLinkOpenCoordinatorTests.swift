import AppKit
import Foundation
import Testing
import struct CmuxSettings.AppCatalogSection
import protocol CmuxWorkspaces.FileOpening

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@Suite("Terminal link open coordinator", .serialized)
struct TerminalLinkOpenCoordinatorTests {
    @Test("Only text and HTML Ghostty actions authorize local export files")
    func ghosttyOpenURLKindProvenance() {
        #expect(TerminalLinkOpenRequest.isLocalExportActionKind(GHOSTTY_ACTION_OPEN_URL_KIND_TEXT))
        #expect(TerminalLinkOpenRequest.isLocalExportActionKind(GHOSTTY_ACTION_OPEN_URL_KIND_HTML))
        #expect(!TerminalLinkOpenRequest.isLocalExportActionKind(GHOSTTY_ACTION_OPEN_URL_KIND_UNKNOWN))
    }

    @Test("SSH file links use the remote preview route even when the same path exists locally")
    @MainActor
    func remoteFileLinkNeverOpensLocalShadow() throws {
        let defaults = makeDefaults()
        let fileURL = try makeHTMLFixture(pathExtension: "txt")
        defer { try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent()) }
        let container = RemotePreviewLinkContainer()
        let fileOpener = RecordingFileOpener()
        let panelID = UUID()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in container },
            externalOpen: { _ in Issue.record("Remote file escaped to external URL opener"); return false },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: fileURL.absoluteString,
            sourceWorkspaceId: UUID(),
            sourcePanelId: panelID,
            workingDirectory: "/remote/project"
        )))
        #expect(container.remoteLinks == [fileURL.absoluteString])
        #expect(container.sourcePanelIDs == [panelID])
        #expect(fileOpener.opened.isEmpty)
    }

    @Test("Folder links reveal in Finder only after the link callback returns")
    @MainActor
    func folderRevealRunsAfterLinkCallback() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-folder-link-\(UUID().uuidString)", isDirectory: true)
        let folder = directory.appendingPathComponent("Tool.app", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let captureURL = directory.appendingPathComponent("open-folder.log")
        let captureKey = "CMUX_UI_TEST_CAPTURE_OPEN_FOLDER_PATH"
        let restoreCapture = overrideEnvironment(captureKey, captureURL.path)
        defer {
            restoreCapture()
            try? FileManager.default.removeItem(at: directory)
        }
        var deferred: [@MainActor @Sendable () -> Void] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: makeDefaults(),
            containerResolver: { _, _ in LocalLinkContainer() },
            externalOpen: { _ in Issue.record("Folder escaped to external URL opener"); return false },
            fileOpen: RecordingFileOpener(),
            deferOperation: { deferred.append($0) }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: folder.path,
            sourceWorkspaceId: UUID(),
            sourcePanelId: UUID(),
            workingDirectory: directory.path
        )))
        #expect(!FileManager.default.fileExists(atPath: captureURL.path))
        #expect(deferred.count == 1)

        deferred.forEach { $0() }
        let revealed = try String(contentsOf: captureURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(revealed == [folder.path])
    }

    @Test("File links with a line open in the editor only after the link callback returns")
    @MainActor
    func editorOpenRunsAfterLinkCallback() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-editor-link-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("main.swift")
        try "print(1)\n".write(to: file, atomically: true, encoding: .utf8)
        let captureURL = directory.appendingPathComponent("open-editor.log")
        let captureKey = "CMUX_UI_TEST_CAPTURE_OPEN_PATH"
        let restoreCapture = overrideEnvironment(captureKey, captureURL.path)
        defer {
            restoreCapture()
            try? FileManager.default.removeItem(at: directory)
        }
        var deferred: [@MainActor @Sendable () -> Void] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: makeDefaults(),
            containerResolver: { _, _ in LocalLinkContainer() },
            externalOpen: { _ in Issue.record("File escaped to external URL opener"); return false },
            fileOpen: RecordingFileOpener(),
            deferOperation: { deferred.append($0) }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: "\(file.path):1",
            sourceWorkspaceId: UUID(),
            sourcePanelId: UUID(),
            workingDirectory: directory.path
        )))
        #expect(!FileManager.default.fileExists(atPath: captureURL.path))
        #expect(deferred.count == 1)

        deferred.forEach { $0() }
        let opened = try String(contentsOf: captureURL, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        #expect(opened == [file.path])
    }

    @Test("Files that leave cmux open only after the link callback returns")
    @MainActor
    func fileOpenRunsAfterLinkCallback() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-link-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("archive.zip")
        try Data([0x50, 0x4B]).write(to: file)
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey)
        let fileOpener = RecordingFileOpener()
        var deferred: [@MainActor @Sendable () -> Void] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in LocalLinkContainer() },
            externalOpen: { _ in Issue.record("File escaped to external URL opener"); return false },
            fileOpen: fileOpener,
            deferOperation: { deferred.append($0) }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: file.path,
            sourceWorkspaceId: UUID(),
            sourcePanelId: UUID(),
            workingDirectory: directory.path
        )))
        #expect(fileOpener.opened.isEmpty)
        #expect(deferred.count == 1)

        deferred.forEach { $0() }
        #expect(fileOpener.opened.map(\.path) == [file.path])
    }

    @Test("URLs bound for the system browser open only after the link callback returns")
    @MainActor
    func externalOpenRunsAfterLinkCallback() throws {
        let defaults = makeDefaults()
        defaults.set(false, forKey: BrowserLinkOpenSettings.openTerminalLinksInCmuxBrowserKey)
        let url = try #require(URL(string: "https://example.com/after-callback"))
        var externallyOpened: [URL] = []
        var deferred: [@MainActor @Sendable () -> Void] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in LocalLinkContainer() },
            externalOpen: { externallyOpened.append($0); return true },
            deferOperation: { deferred.append($0) }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: url.absoluteString,
            sourceWorkspaceId: UUID(),
            sourcePanelId: UUID(),
            workingDirectory: nil
        )))
        #expect(externallyOpened.isEmpty)
        #expect(deferred.count == 1)

        deferred.forEach { $0() }
        #expect(externallyOpened == [url])
    }

    @Test("URLs matching an external-open pattern open only after the link callback returns")
    @MainActor
    func externalPatternOpenRunsAfterLinkCallback() throws {
        let defaults = makeDefaults()
        defaults.set("example.com", forKey: BrowserLinkOpenSettings.browserExternalOpenPatternsKey)
        let url = try #require(URL(string: "https://example.com/pattern"))
        var externallyOpened: [URL] = []
        var deferred: [@MainActor @Sendable () -> Void] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in LocalLinkContainer() },
            externalOpen: { externallyOpened.append($0); return true },
            deferOperation: { deferred.append($0) }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: url.absoluteString,
            sourceWorkspaceId: UUID(),
            sourcePanelId: UUID(),
            workingDirectory: nil
        )))
        #expect(externallyOpened.isEmpty)
        #expect(deferred.count == 1)

        deferred.forEach { $0() }
        #expect(externallyOpened == [url])
    }

    @Test("A deferred external-pattern open that fails does not fall back to the embedded browser")
    @MainActor
    func failedDeferredExternalPatternOpenStaysExternal() throws {
        let defaults = makeDefaults()
        defaults.set(["example.com"], forKey: BrowserLinkOpenSettings.browserExternalOpenPatternsKey)
        let store = DockSplitStore(
            workspaceId: UUID(),
            baseDirectoryProvider: { FileManager.default.temporaryDirectory.path },
            browserAvailabilityProvider: { true }
        )
        defer { store.closeAllPanels() }
        let rootPane = try #require(store.bonsplitController.allPaneIds.first)
        let terminalPanelId = try #require(
            store.newSurface(kind: .terminal, inPane: rootPane, focus: true)
        )
        let url = try #require(URL(string: "https://example.com/fails"))
        var externallyOpened: [URL] = []
        var deferred: [@MainActor @Sendable () -> Void] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, panelId in panelId == terminalPanelId ? store : nil },
            externalOpen: { externallyOpened.append($0); return false },
            deferOperation: { deferred.append($0) }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: url.absoluteString,
            sourceWorkspaceId: nil,
            sourcePanelId: terminalPanelId,
            workingDirectory: nil
        )))
        #expect(externallyOpened.isEmpty)
        #expect(deferred.count == 1)

        deferred.forEach { $0() }
        #expect(externallyOpened == [url])
        #expect(
            store.bonsplitController.allTabIds.compactMap { store.panel(for: $0) as? BrowserPanel }.isEmpty
        )
    }

    private func overrideEnvironment(_ key: String, _ value: String) -> () -> Void {
        let previous = ProcessInfo.processInfo.environment[key]
        setenv(key, value, 1)
        return {
            if let previous {
                setenv(key, previous, 1)
            } else {
                unsetenv(key)
            }
        }
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "terminal-link-open-coordinator-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(false, forKey: BrowserAvailabilitySettings.disabledKey)
        defaults.set(true, forKey: BrowserLinkOpenSettings.openTerminalLinksInCmuxBrowserKey)
        defaults.set(
            true,
            forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey
        )
        return defaults
    }

    @Test("Embedded URL without an owning container falls back externally")
    @MainActor
    func unresolvedSourceFallsBackExternally() throws {
        let defaults = makeDefaults()
        let url = try #require(URL(string: "https://example.com/unresolved"))
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in nil },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            deferOperation: { operation in operation() }
        )

        let handled = coordinator.open(
            TerminalLinkOpenRequest(
                rawValue: url.absoluteString,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: nil
            )
        )

        #expect(handled)
        #expect(externallyOpened == [url])
    }

    @Test("Dock terminal links split once, then reuse the right browser pane")
    @MainActor
    func dockEmbeddedLinksReuseThenSplit() throws {
        let defaults = makeDefaults()
        let store = DockSplitStore(
            workspaceId: UUID(),
            baseDirectoryProvider: { FileManager.default.temporaryDirectory.path },
            browserAvailabilityProvider: { true }
        )
        defer { store.closeAllPanels() }

        let rootPane = try #require(store.bonsplitController.allPaneIds.first)
        let terminalPanelId = try #require(
            store.newSurface(kind: .terminal, inPane: rootPane, focus: true)
        )
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, panelId in
                panelId == terminalPanelId ? store : nil
            },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            deferOperation: { operation in operation() }
        )
        let firstURL = try #require(URL(string: "https://example.com/first"))
        let secondURL = try #require(URL(string: "https://example.com/second"))

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: firstURL.absoluteString,
            sourceWorkspaceId: nil,
            sourcePanelId: terminalPanelId,
            workingDirectory: nil
        )))
        #expect(store.bonsplitController.allPaneIds.count == 2)

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: secondURL.absoluteString,
            sourceWorkspaceId: nil,
            sourcePanelId: terminalPanelId,
            workingDirectory: nil
        )))
        #expect(store.bonsplitController.allPaneIds.count == 2)

        let browserPanels = store.bonsplitController.allTabIds.compactMap {
            store.panel(for: $0) as? BrowserPanel
        }
        #expect(browserPanels.count == 2)
        #expect(Set(browserPanels.compactMap { $0.preferredURLStringForOmnibar() }) == [
            firstURL.absoluteString,
            secondURL.absoluteString,
        ])
        #expect(externallyOpened.isEmpty)
    }

    @Test("A request naming the system browser leaves cmux even with the setting on")
    @MainActor
    func systemBrowserDestinationOverridesTheSetting() throws {
        // "Open Link in Default Browser" in the terminal context menu must mean
        // what it says on a link the setting would have embedded, otherwise the
        // item is indistinguishable from the one above it.
        let defaults = makeDefaults()
        let store = DockSplitStore(
            workspaceId: UUID(),
            baseDirectoryProvider: { FileManager.default.temporaryDirectory.path },
            browserAvailabilityProvider: { true }
        )
        defer { store.closeAllPanels() }

        let rootPane = try #require(store.bonsplitController.allPaneIds.first)
        let terminalPanelId = try #require(
            store.newSurface(kind: .terminal, inPane: rootPane, focus: true)
        )
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, panelId in
                panelId == terminalPanelId ? store : nil
            },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            deferOperation: { operation in operation() }
        )
        let url = try #require(URL(string: "https://example.com/system"))

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: url.absoluteString,
            sourceWorkspaceId: nil,
            sourcePanelId: terminalPanelId,
            workingDirectory: nil,
            destination: .systemBrowser
        )))

        #expect(externallyOpened == [url])
        #expect(store.bonsplitController.allPaneIds.count == 1)
    }

    @Test("A request naming the cmux browser embeds even with the setting off")
    @MainActor
    func cmuxBrowserDestinationOverridesTheSetting() throws {
        let defaults = makeDefaults()
        defaults.set(false, forKey: BrowserLinkOpenSettings.openTerminalLinksInCmuxBrowserKey)
        let store = DockSplitStore(
            workspaceId: UUID(),
            baseDirectoryProvider: { FileManager.default.temporaryDirectory.path },
            browserAvailabilityProvider: { true }
        )
        defer { store.closeAllPanels() }

        let rootPane = try #require(store.bonsplitController.allPaneIds.first)
        let terminalPanelId = try #require(
            store.newSurface(kind: .terminal, inPane: rootPane, focus: true)
        )
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, panelId in
                panelId == terminalPanelId ? store : nil
            },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            deferOperation: { operation in operation() }
        )
        let url = try #require(URL(string: "https://example.com/embedded"))

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: url.absoluteString,
            sourceWorkspaceId: nil,
            sourcePanelId: terminalPanelId,
            workingDirectory: nil,
            destination: .cmuxBrowser
        )))

        #expect(externallyOpened.isEmpty)
        let browserPanels = store.bonsplitController.allTabIds.compactMap {
            store.panel(for: $0) as? BrowserPanel
        }
        #expect(browserPanels.compactMap { $0.preferredURLStringForOmnibar() } == [url.absoluteString])
    }

    @Test(
        "Visible HTML paths open in Browser instead of File Preview",
        arguments: ["html", "htm"]
    )
    @MainActor
    func visibleHTMLPathOpensInBrowser(pathExtension: String) throws {
        _ = NSApplication.shared
        let defaults = makeDefaults()
        let htmlURL = try makeHTMLFixture(pathExtension: pathExtension)
        defer { try? FileManager.default.removeItem(at: htmlURL.deletingLastPathComponent()) }

        let workspace = Workspace()
        defer { workspace.teardownAllPanels() }
        let sourcePanelId = try #require(workspace.focusedPanelId)

        #expect(CommandClickFileOpenRouter.openInCmux(
            workspace: workspace,
            sourcePanelId: sourcePanelId,
            filePath: htmlURL.path,
            defaults: defaults
        ))

        let browser = try #require(
            workspace.panels.values.compactMap { $0 as? BrowserPanel }.first
        )
        #expect(browser.currentURL?.standardizedFileURL == htmlURL.standardizedFileURL)
        #expect(!workspace.panels.values.contains { $0 is FilePreviewPanel })
    }

    @Test("Dock HTML paths open in Browser instead of externally")
    @MainActor
    func dockHTMLPathOpensInBrowser() throws {
        let defaults = makeDefaults()
        let htmlURL = try makeHTMLFixture(pathExtension: "html")
        defer { try? FileManager.default.removeItem(at: htmlURL.deletingLastPathComponent()) }

        let store = DockSplitStore(
            workspaceId: UUID(),
            baseDirectoryProvider: { FileManager.default.temporaryDirectory.path },
            browserAvailabilityProvider: { true }
        )
        defer { store.closeAllPanels() }

        let rootPane = try #require(store.bonsplitController.allPaneIds.first)
        let terminalPanelId = try #require(
            store.newSurface(kind: .terminal, inPane: rootPane, focus: true)
        )
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, panelId in
                panelId == terminalPanelId ? store : nil
            },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            deferOperation: { operation in operation() }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: htmlURL.path,
            sourceWorkspaceId: nil,
            sourcePanelId: terminalPanelId,
            workingDirectory: nil
        )))

        let browserPanels = store.bonsplitController.allTabIds.compactMap {
            store.panel(for: $0) as? BrowserPanel
        }
        #expect(browserPanels.count == 1)
        #expect(browserPanels.first?.currentURL?.standardizedFileURL == htmlURL.standardizedFileURL)
        #expect(externallyOpened.isEmpty)
    }

    @Test("Local file external opens honor the preferred editor, not the raw system opener")
    @MainActor
    func localFileExternalOpenHonorsPreferredEditor() throws {
        let defaults = makeDefaults()
        // The reporter's configuration from issue #10222: a preferred editor is
        // set, terminal links in the cmux browser are off, and supported-file
        // routing is off, so the file must go to exactly one external handler —
        // the preferred editor.
        defaults.set(
            "/usr/bin/true",
            forKey: AppCatalogSection().preferredEditor.userDefaultsKey
        )
        defaults.set(false, forKey: BrowserLinkOpenSettings.openTerminalLinksInCmuxBrowserKey)
        defaults.set(
            false,
            forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey
        )

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-preferred-editor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("photo.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fileURL)

        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in LocalLinkContainer() },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            deferOperation: { operation in operation() }
        )

        let handled = coordinator.open(
            TerminalLinkOpenRequest(
                rawValue: fileURL.path,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: nil
            )
        )

        #expect(handled)
        #expect(
            externallyOpened.isEmpty,
            "A local file open must be routed through the preferred-editor seam when app.preferredEditor is configured, never handed to the raw system opener (issue #10222)."
        )
    }

    @Test("Local file external opens are handed to the injected file-opening seam")
    @MainActor
    func localFileExternalOpenRoutesThroughFileOpeningSeam() throws {
        let defaults = makeDefaults()
        defaults.set(false, forKey: BrowserLinkOpenSettings.openTerminalLinksInCmuxBrowserKey)
        defaults.set(
            false,
            forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey
        )

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-open-seam-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("photo.png")
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: fileURL)

        var externallyOpened: [URL] = []
        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in LocalLinkContainer() },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        let handled = coordinator.open(
            TerminalLinkOpenRequest(
                rawValue: fileURL.path,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: nil
            )
        )

        #expect(handled)
        #expect(fileOpener.opened == [URL(fileURLWithPath: fileURL.path)])
        #expect(externallyOpened.isEmpty)
    }

    @Test("A local path that names no file opens nothing (cx-do47)")
    @MainActor
    func missingLocalPathOpensNothing() throws {
        let defaults = makeDefaults()
        defaults.set(false, forKey: BrowserLinkOpenSettings.openTerminalLinksInCmuxBrowserKey)
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-missing-\(UUID().uuidString)/reports.")
        var externallyOpened: [URL] = []
        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in LocalLinkContainer() },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        let handled = coordinator.open(
            TerminalLinkOpenRequest(
                rawValue: missing.path,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: nil
            )
        )

        #expect(!handled)
        #expect(fileOpener.opened.isEmpty)
        #expect(externallyOpened.isEmpty)
    }

    @Test("Explicit file URLs with locations keep the URL handler route")
    @MainActor
    func explicitFileURLWithLocationDoesNotUsePreferredEditor() throws {
        let defaults = makeDefaults()
        defaults.set(false, forKey: BrowserLinkOpenSettings.openTerminalLinksInCmuxBrowserKey)
        defaults.set(false, forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-url-location-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("main.swift")
        try "print(\"hello\")\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let marker = directory.appendingPathComponent("preferred-editor-used")
        let editorScript = directory.appendingPathComponent("editor.sh")
        try #"""
        #!/bin/sh
        touch '#(marker.path)'
        """#.write(to: editorScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: editorScript.path)
        defaults.set(editorScript.path, forKey: AppCatalogSection().preferredEditor.userDefaultsKey)

        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in LocalLinkContainer() },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )
        let rawValue = URL(fileURLWithPath: fileURL.path).absoluteString + ":42"
        let expectedURL = try #require(URL(string: rawValue))

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: rawValue,
            sourceWorkspaceId: nil,
            sourcePanelId: UUID(),
            workingDirectory: directory.path
        )))
        #expect(fileOpener.opened == [expectedURL])
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test("Explicit local file URLs use cmux preview when supported-file routing is enabled")
    @MainActor
    func explicitLocalFileURLRoutesToCmuxPreview() throws {
        let defaults = makeDefaults()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-url-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("notes with spaces-文.txt")
        try "preview me\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let container = LocalLinkContainer()
        let fileOpener = RecordingFileOpener()
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in container },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: fileURL.absoluteString,
            sourceWorkspaceId: nil,
            sourcePanelId: UUID(),
            workingDirectory: directory.path
        )))
        #expect(container.deferredFilePaths == [fileURL.path])
        #expect(fileOpener.opened.isEmpty)
        #expect(externallyOpened.isEmpty)
    }

    @Test("Explicit local file URLs stay external when supported-file routing is disabled")
    @MainActor
    func explicitLocalFileURLRespectsDisabledCmuxRouting() throws {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppCatalogSection().openSupportedFilesInCmux.userDefaultsKey)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-file-url-external-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("notes with spaces-文.txt")
        try "open externally\n".write(to: fileURL, atomically: true, encoding: .utf8)

        let container = LocalLinkContainer()
        let fileOpener = RecordingFileOpener()
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in container },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: fileURL.absoluteString,
            sourceWorkspaceId: nil,
            sourcePanelId: UUID(),
            workingDirectory: directory.path
        )))
        #expect(container.deferredFilePaths.isEmpty)
        #expect(fileOpener.opened == [fileURL])
        #expect(externallyOpened.isEmpty)
    }

    @Test("Web URLs still open through the raw system opener with a preferred editor configured")
    @MainActor
    func webURLExternalOpenIgnoresPreferredEditor() throws {
        let defaults = makeDefaults()
        defaults.set(
            "/usr/bin/true",
            forKey: AppCatalogSection().preferredEditor.userDefaultsKey
        )
        defaults.set(false, forKey: BrowserLinkOpenSettings.openTerminalLinksInCmuxBrowserKey)

        let url = try #require(URL(string: "https://example.com/reference"))
        var externallyOpened: [URL] = []
        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in nil },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        let handled = coordinator.open(
            TerminalLinkOpenRequest(
                rawValue: url.absoluteString,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: nil
            )
        )

        #expect(handled)
        #expect(externallyOpened == [url])
        #expect(fileOpener.opened.isEmpty)
    }

    @Test("Configured external URL rules bypass the embedded terminal browser")
    @MainActor
    func configuredExternalURLRuleUsesSystemBrowser() throws {
        let defaults = makeDefaults()
        defaults.set(
            [".*example\\.com.*"],
            forKey: BrowserLinkOpenSettings.browserExternalOpenPatternsKey
        )

        let store = DockSplitStore(
            workspaceId: UUID(),
            baseDirectoryProvider: { FileManager.default.temporaryDirectory.path },
            browserAvailabilityProvider: { true }
        )
        defer { store.closeAllPanels() }
        let rootPane = try #require(store.bonsplitController.allPaneIds.first)
        let terminalPanelId = try #require(
            store.newSurface(kind: .terminal, inPane: rootPane, focus: true)
        )
        let url = try #require(URL(string: "https://example.com/"))
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, panelId in
                panelId == terminalPanelId ? store : nil
            },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return true
            },
            deferOperation: { operation in operation() }
        )

        #expect(coordinator.open(TerminalLinkOpenRequest(
            rawValue: url.absoluteString,
            sourceWorkspaceId: nil,
            sourcePanelId: terminalPanelId,
            workingDirectory: nil
        )))
        #expect(externallyOpened == [url])
        #expect(
            store.bonsplitController.allTabIds.compactMap { store.panel(for: $0) as? BrowserPanel }.isEmpty
        )
    }

    @Test("Configured external URL opener failure does not fall back to embedded browser")
    @MainActor
    func configuredExternalURLRulePropagatesOpenerFailure() throws {
        let defaults = makeDefaults()
        defaults.set(
            ["example.com"],
            forKey: BrowserLinkOpenSettings.browserExternalOpenPatternsKey
        )

        let store = DockSplitStore(
            workspaceId: UUID(),
            baseDirectoryProvider: { FileManager.default.temporaryDirectory.path },
            browserAvailabilityProvider: { true }
        )
        defer { store.closeAllPanels() }
        let rootPane = try #require(store.bonsplitController.allPaneIds.first)
        let terminalPanelId = try #require(
            store.newSurface(kind: .terminal, inPane: rootPane, focus: true)
        )
        let url = try #require(URL(string: "https://example.com/"))
        var externallyOpened: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, panelId in
                panelId == terminalPanelId ? store : nil
            },
            externalOpen: { openedURL in
                externallyOpened.append(openedURL)
                return false
            },
            reportsOutsideOpenResult: true,
            deferOperation: { operation in operation() }
        )

        #expect(!coordinator.open(TerminalLinkOpenRequest(
            rawValue: url.absoluteString,
            sourceWorkspaceId: nil,
            sourcePanelId: terminalPanelId,
            workingDirectory: nil
        )))
        #expect(externallyOpened == [url])
        #expect(
            store.bonsplitController.allTabIds.compactMap { store.panel(for: $0) as? BrowserPanel }.isEmpty
        )
    }

    @Test(
        "Links from a terminal on another machine never open a file on this Mac",
        arguments: [false, true]
    )
    @MainActor
    func remoteTerminalLinksNeverOpenLocalFiles(remoteInitiated: Bool) throws {
        let defaults = makeDefaults()
        let directory = try makeLaunchableFixtures()
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = CloudGuestURLTestContainer()
        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in container },
            externalOpen: { url in Issue.record("Remote file link escaped to \(url)"); return true },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        for rawValue in launchableRawValues(in: directory) {
            #expect(!coordinator.open(TerminalLinkOpenRequest(
                rawValue: rawValue,
                sourceWorkspaceId: UUID(),
                sourcePanelId: UUID(),
                workingDirectory: directory.path,
                isRemoteInitiated: remoteInitiated
            )), "\(rawValue)")
        }
        #expect(fileOpener.opened.isEmpty)
        #expect(container.opened.isEmpty)
    }

    @Test("A remote-initiated open never reaches a file on this Mac")
    @MainActor
    func remoteInitiatedOpenNeverOpensLocalFile() throws {
        let defaults = makeDefaults()
        let directory = try makeLaunchableFixtures()
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = LocalLinkContainer()
        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in container },
            externalOpen: { url in Issue.record("Remote-initiated file open escaped to \(url)"); return true },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        for rawValue in launchableRawValues(in: directory) {
            #expect(!coordinator.open(TerminalLinkOpenRequest(
                rawValue: rawValue,
                sourceWorkspaceId: UUID(),
                sourcePanelId: UUID(),
                workingDirectory: directory.path,
                isRemoteInitiated: true
            )), "\(rawValue)")
        }
        #expect(fileOpener.opened.isEmpty)
        #expect(container.deferredFilePaths.isEmpty)
    }

    @Test("A remote-initiated web link fails closed before browser routing")
    @MainActor
    func remoteInitiatedWebLinkFailsClosedBeforeRouting() throws {
        let defaults = makeDefaults()
        let container = CloudGuestURLTestContainer()
        var external: [URL] = []
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in container },
            externalOpen: { url in
                external.append(url)
                return true
            },
            deferOperation: { operation in operation() }
        )

        #expect(!coordinator.open(TerminalLinkOpenRequest(
            rawValue: "https://example.com/login",
            sourceWorkspaceId: UUID(),
            sourcePanelId: UUID(),
            workingDirectory: nil,
            isRemoteInitiated: true
        )))
        #expect(container.opened.isEmpty)
        #expect(external.isEmpty)
    }

    @Test("File links from a terminal cmux cannot place never open a file on this Mac")
    @MainActor
    func unplacedTerminalLinkNeverOpensLocalFile() throws {
        let defaults = makeDefaults()
        let directory = try makeLaunchableFixtures()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileOpener = RecordingFileOpener()
        let coordinator = TerminalLinkOpenCoordinator(
            defaults: defaults,
            containerResolver: { _, _ in nil },
            externalOpen: { url in Issue.record("Unplaced file link escaped to \(url)"); return true },
            fileOpen: fileOpener,
            deferOperation: { operation in operation() }
        )

        for rawValue in launchableRawValues(in: directory) {
            #expect(!coordinator.open(TerminalLinkOpenRequest(
                rawValue: rawValue,
                sourceWorkspaceId: nil,
                sourcePanelId: UUID(),
                workingDirectory: directory.path
            )), "\(rawValue)")
        }
        #expect(fileOpener.opened.isEmpty)
    }

    /// Files that macOS would launch or render if handed to the system opener.
    private func makeLaunchableFixtures() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-remote-file-link-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("Tool.app/Contents", isDirectory: true),
            withIntermediateDirectories: true
        )
        for name in ["run.command", "notes.md", "index.html"] {
            try "echo fixture\n".write(
                to: directory.appendingPathComponent(name),
                atomically: true,
                encoding: .utf8
            )
        }
        return directory
    }

    private func launchableRawValues(in directory: URL) -> [String] {
        [
            directory.appendingPathComponent("Tool.app", isDirectory: true).absoluteString,
            directory.appendingPathComponent("run.command").absoluteString,
            directory.appendingPathComponent("run.command").path,
            directory.appendingPathComponent("notes.md").path,
            directory.appendingPathComponent("index.html").path
        ]
    }

    private func makeHTMLFixture(pathExtension: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-html-click-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("index.\(pathExtension)")
        try "<h1>hello</h1><p style=\"color:green\">rendered</p>".write(
            to: fileURL,
            atomically: true,
            encoding: .utf8
        )
        return fileURL
    }
}

@MainActor
private final class RemotePreviewLinkContainer: TerminalLinkOpenContainer {
    var remoteLinks: [String] = []
    var sourcePanelIDs: [UUID] = []
    var terminalLinkContainerDebugName: String { "remote-preview-test" }
    func terminalLinkWorkingDirectory(for sourcePanelId: UUID) -> String? { "/remote/project" }
    func terminalLinkIsRemoteTerminal(_ sourcePanelId: UUID) -> Bool { true }
    func cloudTerminalLinkTarget(url: URL, sourcePanelId: UUID) -> CloudTerminalLinkTarget? { nil }
    func deferRemoteTerminalFileLinkOpen(sourcePanelId: UUID, rawValue: String) -> Bool {
        sourcePanelIDs.append(sourcePanelId)
        remoteLinks.append(rawValue)
        return true
    }
    func deferTerminalFileLinkOpen(
        sourcePanelId: UUID,
        filePath: String,
        fallback: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        Issue.record("Remote file reached local file route")
        return false
    }
    func openTerminalBrowserLink(url: URL, sourcePanelId: UUID, focus: Bool) -> Bool { false }
}

/// A terminal that runs on this Mac.
@MainActor
private final class LocalLinkContainer: TerminalLinkOpenContainer {
    private(set) var deferredFilePaths: [String] = []
    var terminalLinkContainerDebugName: String { "local-test" }
    func terminalLinkWorkingDirectory(for sourcePanelId: UUID) -> String? { nil }
    func terminalLinkIsRemoteTerminal(_ sourcePanelId: UUID) -> Bool { false }
    func cloudTerminalLinkTarget(url: URL, sourcePanelId: UUID) -> CloudTerminalLinkTarget? { nil }
    func deferTerminalFileLinkOpen(
        sourcePanelId: UUID,
        filePath: String,
        fallback: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        deferredFilePaths.append(filePath)
        return true
    }
    func openTerminalBrowserLink(url: URL, sourcePanelId: UUID, focus: Bool) -> Bool { false }
}

/// Records URLs handed to the coordinator's file-opening seam.
@MainActor
private final class RecordingFileOpener: FileOpening {
    private(set) var opened: [URL] = []

    func open(_ url: URL) {
        opened.append(url)
    }
}
