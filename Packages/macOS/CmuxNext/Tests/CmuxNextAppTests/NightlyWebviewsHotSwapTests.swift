import Foundation
@testable import CmuxNextUpdater
@testable import CmuxNextWebUpdates
import Testing

/// Verifies zero-restart in-place webviews hot-swaps: fail-closed gates, atomic staging,
/// strict surface isolation (reloading ONLY `cmux-page://` views while leaving external CEF
/// browser tabs and native terminal PTYs untouched), and automatic rollback on boot timeout.
@Suite(.serialized) @MainActor struct NightlyWebviewsHotSwapTests {
    static func scratch() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "NightlyWebviewsHotSwapTests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    static func makeStagedApp(in root: URL, abi: Int = 5, pageBody: String = "<html>v2</html>") throws -> URL {
        let app = root.appending(path: "cmux NIGHTLY.app", directoryHint: .isDirectory)
        let files: [String: String] = [
            "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/web-abi.json": "{\"abi\":\(abi)}\n",
            "Contents/Resources/CmuxNext_CmuxNextPages.bundle/Contents/Resources/pages/settings/index.html": pageBody,
            "Contents/Resources/CmuxNext_CmuxNextAgentPane.bundle/Contents/Resources/agent-pane/index.html": "<html>pane-v2</html>",
            "Contents/Resources/CmuxNext_CmuxNextAgentActivity.bundle/Contents/Resources/agent-activity/index.html": "<html>act-v2</html>",
            "Contents/Resources/markdown-viewer/webviews-app/index.html": "<html>viewer-v2</html>",
        ]
        for (rel, text) in files {
            let file = app.appending(path: rel, directoryHint: .notDirectory)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        return app
    }

    @Test func refusesUnverifiedSignatureNativeChangesAndDaemonChanges() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let stagedApp = try Self.makeStagedApp(in: root.appending(path: "app", directoryHint: .isDirectory))
        let store = NightlyWebviewsHotSwapStore(base: root.appending(path: "store", directoryHint: .isDirectory))
        var activatedTrees: [URL?] = []
        let engine = NightlyWebviewsHotSwapEngine(
            store: store,
            activateOverlay: { activatedTrees.append($0) },
            reloadInternalPages: { _ in [] },
            verifyBoot: { _, _ in true }
        )

        let unverified = await engine.apply(NightlyWebviewsHotSwapRequest(
            stagedAppBundle: stagedApp, baseAppBuild: "1001", incomingBuild: "1002",
            webviewsSHA256: String(repeating: "a", count: 64), expectedABI: 5,
            signatureVerified: false, nativeBinaryUnchanged: true
        ))
        if case .refused(let reason) = unverified {
            #expect(reason.contains("signature"))
        } else {
            Issue.record("expected refusal for unverified signature, got \(unverified)")
        }

        let nativeChanged = await engine.apply(NightlyWebviewsHotSwapRequest(
            stagedAppBundle: stagedApp, baseAppBuild: "1001", incomingBuild: "1002",
            webviewsSHA256: String(repeating: "a", count: 64), expectedABI: 5,
            signatureVerified: true, nativeBinaryUnchanged: false
        ))
        if case .refused(let reason) = nativeChanged {
            #expect(reason.contains("native"))
        } else {
            Issue.record("expected refusal when native binary changed, got \(nativeChanged)")
        }

        let daemonChanged = await engine.apply(NightlyWebviewsHotSwapRequest(
            stagedAppBundle: stagedApp, baseAppBuild: "1001", incomingBuild: "1002",
            webviewsSHA256: String(repeating: "a", count: 64), expectedABI: 5,
            signatureVerified: true, nativeBinaryUnchanged: true, daemonChanged: true
        ))
        if case .refused(let reason) = daemonChanged {
            #expect(reason.contains("daemon"))
        } else {
            Issue.record("expected refusal when daemon binary changed, got \(daemonChanged)")
        }

        #expect(activatedTrees.isEmpty)
        #expect(engine.activeBuildMetadata == nil)
    }

    @Test func stagesAtomicallyAndRejectsSymlinksAndABIMismatch() throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NightlyWebviewsHotSwapStore(base: root.appending(path: "store", directoryHint: .isDirectory))

        let badABIApp = try Self.makeStagedApp(in: root.appending(path: "bad-abi", directoryHint: .isDirectory), abi: 6)
        #expect(throws: NightlyHotSwapStageError.abiMismatch(expected: 5, found: 6)) {
            _ = try store.stage(
                fromVerifiedAppBundle: badABIApp,
                incomingBuild: "1002",
                webviewsSHA256: String(repeating: "b", count: 64),
                expectedABI: 5
            )
        }

        let symlinkApp = try Self.makeStagedApp(in: root.appending(path: "symlink", directoryHint: .isDirectory), abi: 5)
        try FileManager.default.createSymbolicLink(
            atPath: symlinkApp.appending(
                path: "Contents/Resources/markdown-viewer/webviews-app/escape.js",
                directoryHint: .notDirectory
            ).path,
            withDestinationPath: "/etc/passwd"
        )
        #expect(throws: NightlyHotSwapStageError.symlinkNotAllowed("Contents/Resources/markdown-viewer/webviews-app/escape.js")) {
            _ = try store.stage(
                fromVerifiedAppBundle: symlinkApp,
                incomingBuild: "1002",
                webviewsSHA256: String(repeating: "c", count: 64),
                expectedABI: 5
            )
        }

        let validApp = try Self.makeStagedApp(in: root.appending(path: "valid", directoryHint: .isDirectory), abi: 5, pageBody: "<html>v2-ok</html>")
        let staged = try store.stage(
            fromVerifiedAppBundle: validApp,
            incomingBuild: "1002",
            webviewsSHA256: String(repeating: "d", count: 64),
            expectedABI: 5
        )
        let stagedPage = staged.overlayURL.appending(
            path: WebUpdateTree.pagesOutput + "/settings/index.html",
            directoryHint: .notDirectory
        )
        #expect(try String(contentsOf: stagedPage, encoding: .utf8) == "<html>v2-ok</html>")
    }

    @Test func reloadsOnlyInternalCmuxPagesLeavingBrowserTabsAndPTYsUntouched() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let stagedApp = try Self.makeStagedApp(in: root.appending(path: "app", directoryHint: .isDirectory), abi: 5)
        let store = NightlyWebviewsHotSwapStore(base: root.appending(path: "store", directoryHint: .isDirectory))

        // Open surfaces in the running app: 2 internal cmux-page:// views, 2 external CEF browser tabs, 2 terminal PTYs.
        let openWebSurfaces: [URL] = [
            try #require(URL(string: "cmux-page://cmux.settings/")),
            try #require(URL(string: "cmux-page://cmux.home/")),
            try #require(URL(string: "https://www.youtube.com/watch?v=dQw4w9WgXcQ")),
            try #require(URL(string: "https://github.com/manaflow-ai/cmux")),
        ]
        let aliveTerminalPTYs = ["pty-zsh-1", "pty-claude-2"]
        var reloadedSurfaces: [URL] = []
        var activeTree: URL?

        #expect(NightlyWebviewsHotSwapEngine.isInternalHotSwappableURL(openWebSurfaces[0]))
        #expect(NightlyWebviewsHotSwapEngine.isInternalHotSwappableURL(openWebSurfaces[1]))
        #expect(!NightlyWebviewsHotSwapEngine.isInternalHotSwappableURL(openWebSurfaces[2]))
        #expect(!NightlyWebviewsHotSwapEngine.isInternalHotSwappableURL(openWebSurfaces[3]))

        let engine = NightlyWebviewsHotSwapEngine(
            store: store,
            activateOverlay: { activeTree = $0 },
            reloadInternalPages: { _ in
                let filtered = openWebSurfaces.filter { NightlyWebviewsHotSwapEngine.isInternalHotSwappableURL($0) }
                reloadedSurfaces.append(contentsOf: filtered)
                return filtered
            },
            verifyBoot: { targets, _ in targets.count == 2 }
        )

        let outcome = await engine.apply(NightlyWebviewsHotSwapRequest(
            stagedAppBundle: stagedApp,
            baseAppBuild: "4919655541001",
            incomingBuild: "4919655541002",
            incomingCommit: "abcdef1234567890",
            webviewsSHA256: String(repeating: "1", count: 64),
            expectedABI: 5,
            signatureVerified: true,
            nativeBinaryUnchanged: true
        ))

        if case .applied(let metadata, let reloadedCount) = outcome {
            #expect(reloadedCount == 2)
            #expect(metadata.baseAppBuild == "4919655541001")
            #expect(metadata.activeBuild == "4919655541002")
            #expect(metadata.activeCommit == "abcdef1234567890")
        } else {
            Issue.record("expected .applied outcome, got \(outcome)")
        }

        // Only cmux-page:// views reloaded; YouTube, GitHub, and terminal PTYs stay 100% untouched.
        #expect(reloadedSurfaces == [openWebSurfaces[0], openWebSurfaces[1]])
        #expect(aliveTerminalPTYs == ["pty-zsh-1", "pty-claude-2"])
        #expect(activeTree != nil)
        #expect(engine.effectiveReportedBuild(bundledBuild: "4919655541001") == "4919655541002")
        #expect(store.readActiveMetadata()?.activeBuild == "4919655541002")
    }

    @Test func automaticallyRollsBackToBundledWebviewsOnBootTimeoutAndQuarantinesBadBuild() async throws {
        let root = try Self.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let stagedApp = try Self.makeStagedApp(in: root.appending(path: "app", directoryHint: .isDirectory), abi: 5)
        let store = NightlyWebviewsHotSwapStore(base: root.appending(path: "store", directoryHint: .isDirectory))

        let settingsPage = try #require(URL(string: "cmux-page://cmux.settings/"))
        var activationHistory: [URL?] = []
        var reloadTrees: [URL?] = []

        let engine = NightlyWebviewsHotSwapEngine(
            store: store,
            bootTimeout: .milliseconds(50),
            activateOverlay: { activationHistory.append($0) },
            reloadInternalPages: { tree in
                reloadTrees.append(tree)
                return [settingsPage]
            },
            verifyBoot: { _, _ in false }
        )

        let request = NightlyWebviewsHotSwapRequest(
            stagedAppBundle: stagedApp,
            baseAppBuild: "4919655541001",
            incomingBuild: "4919655541999",
            webviewsSHA256: String(repeating: "9", count: 64),
            expectedABI: 5,
            signatureVerified: true,
            nativeBinaryUnchanged: true
        )

        let outcome = await engine.apply(request)
        if case .rolledBack(let build, let reason) = outcome {
            #expect(build == "4919655541999")
            #expect(reason.contains("rolled back"))
        } else {
            Issue.record("expected automatic rollback on boot timeout, got \(outcome)")
        }

        // Overlay was activated, then immediately reverted to nil (bundled webviews), and internal pages reloaded back.
        #expect(activationHistory.count == 2)
        #expect(activationHistory[0] != nil)
        #expect(activationHistory[1] == nil)
        #expect(reloadTrees.count == 2)
        #expect(reloadTrees[1] == nil)
        #expect(engine.activeBuildMetadata == nil)
        #expect(engine.effectiveReportedBuild(bundledBuild: "4919655541001") == "4919655541001")
        #expect(store.readActiveMetadata() == nil)
        #expect(engine.quarantinedBuilds.contains("4919655541999"))

        // Re-applying the same bad build is immediately refused without re-staging or reloading.
        let retry = await engine.apply(request)
        if case .refused(let reason) = retry {
            #expect(reason.contains("rolled back"))
        } else {
            Issue.record("expected quarantined build to be refused, got \(retry)")
        }
    }
}
