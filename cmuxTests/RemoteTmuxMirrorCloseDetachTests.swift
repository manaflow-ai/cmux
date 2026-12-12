import AppKit
import Bonsplit
import CmuxControlSocket
import CmuxSettings
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// Regression coverage for the remote-tmux mirror close contract
/// (https://github.com/manaflow-ai/cmux/pull/7264 review): closing a mirrored
/// remote-tmux workspace must DETACH from the remote session, never `kill-session`
/// it. The ssh-tmux author flagged that with mirrors living as plain workspaces in
/// the current window, the natural "close this tab to get it off my screen" gesture
/// would silently kill the user's live tmux session on the server. Killing a remote
/// session is only ever an explicit disconnect action, never a side effect of
/// closing a tab, a window, or quitting the app.
///
/// The seam that used to translate a tab close into "kill on commit" is
/// `TabManager.markRemoteTmuxKillOnWindowCloseIfNeeded`, which set the window
/// kill-on-close marker in `RemoteTmuxWindowRegistry`. After the fix that seam must
/// never mark a mirror for kill, so every close path (non-last tab, last-tab window
/// close, and the app-quit deferral gate) detaches and the remote session survives.
/// The marker is set-then-consumed synchronously inside the real close gesture, so
/// this test exercises the marking decision directly to observe it deterministically.
@MainActor
@Suite(.serialized, .exclusiveAppContext) struct RemoteTmuxMirrorCloseDetachTests {
    fileprivate let sshOverrideKey = "CMUX_REMOTE_TMUX_SSH_FOR_TESTING"
    private let sshLogKey = "CMUX_PR7264_SSH_LOG"

    enum BatchCloseState: CaseIterable {
        case connected, reconnecting, cancelled
    }

    @Test(arguments: [false, true], BatchCloseState.allCases)
    func closeOtherTabsRoutesRemoteWindows(
        contextMenu: Bool,
        state: BatchCloseState
    ) throws {
        let reconnecting = state == .reconnecting
        let acceptConfirmation = state != .cancelled
        let harness = try RemoteTmuxSessionMirrorLayoutHarness(
            initialWindowLines: (1...4).map {
                "@\($0) abcd,80x24,0,0,\($0 * 11) abcd,80x24,0,0,\($0 * 11) [] tab\($0)"
            },
            initialRectsByWindow: Dictionary(uniqueKeysWithValues: (1...4).map {
                ($0, ["%\($0 * 11) 0 0 80 24 1 off :zsh"])
            })
        )
        defer {
            harness.connection.stop()
            harness.tearDown()
        }
        let appDelegate = try #require(AppDelegate.shared)
        let controller = appDelegate.remoteTmuxController
        let key = "close-other-tabs-\(UUID().uuidString)"
        controller.insertSessionMirror(harness.sessionMirror, forKey: key)
        defer { controller.removeSessionMirror(forKey: key) }

        let workspace = harness.workspace
        let pane = try #require(workspace.bonsplitController.allPaneIds.first)
        let tabs = workspace.bonsplitController.tabs(inPane: pane)
        try #require(tabs.count == 4)
        let retainedTab = tabs[1]
        workspace.bonsplitController.selectTab(retainedTab.id)
        let pinnedPanelID = try #require(workspace.panelIdFromSurfaceId(tabs[0].id))
        workspace.setPanelPinned(panelId: pinnedPanelID, pinned: true)
        try #require(workspace.isPanelPinned(pinnedPanelID))
        let expectedWindowIDs = try [tabs[2], tabs[3]].map { tab in
            let panelID = try #require(workspace.panelIdFromSurfaceId(tab.id))
            return try #require(harness.sessionMirror.windowId(forPanel: panelID))
        }
        let warningStore = CloseTabWarningStore(defaults: harness.manager.closeTabWarningDefaults)
        let previousWarning = warningStore.warnsBeforeClosingTab
        warningStore.setWarnsBeforeClosingTab(true)
        defer { warningStore.setWarnsBeforeClosingTab(previousWarning) }
        var promptCount = 0
        harness.manager.confirmCloseHandler = { _, _, _ in
            promptCount += 1
            return acceptConfirmation
        }
        if reconnecting { harness.connection.beginReconnecting() }

        if contextMenu {
            workspace.splitTabBar(
                workspace.bonsplitController,
                didRequestTabContextAction: .closeOthers,
                for: retainedTab,
                inPane: pane
            )
        } else {
            harness.manager.closeOtherTabsInFocusedPaneWithConfirmation()
        }

        // The keyboard and main-menu path asks whenever the Close Tab warning
        // is on. The tab context menu asks only when a tab has a running
        // process, which these idle mirror tabs don't, so it closes without a
        // prompt and a cancelled confirmation cannot happen there.
        let expectsPrompt = !contextMenu
        let closeProceeds = !reconnecting && (!expectsPrompt || acceptConfirmation)
        #expect(promptCount == (expectsPrompt ? 1 : 0))
        // Remote tabs remain until tmux acknowledges their removal. Rejected
        // and cancelled requests must leave both local and remote tabs alone.
        #expect(Set(workspace.bonsplitController.tabs(inPane: pane).map(\.id)) == Set(tabs.map(\.id)))
        #expect(workspace.bonsplitController.selectedTab(inPane: pane)?.id == retainedTab.id)
        harness.writer.close()
        let data = try harness.pipe.fileHandleForReading.readToEnd() ?? Data()
        let killCommands = String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .filter { $0.hasPrefix("kill-window ") }
            .map(String.init)
        #expect(killCommands == (closeProceeds
            ? expectedWindowIDs.map { "kill-window -t @\($0)" }
            : []))
    }

    /// The mark seam must NOT flag a mirror workspace's window for kill-on-close:
    /// the close detaches, the remote tmux session survives for resume. Before the
    /// fix this marked the window for kill; after, it never does.
    @Test func markSeamDoesNotMarkMirrorForKill() throws {
        let harness = try Harness()
        defer { harness.tearDown() }

        harness.workspace.isRemoteTmuxMirror = true
        harness.manager.markRemoteTmuxKillOnWindowCloseIfNeeded(for: [harness.workspace])

        #expect(
            !harness.appDelegate.remoteTmuxController
                .windowsMarkedForKillOnClose()
                .contains(harness.windowId)
        )
    }

    /// The v2 socket close path must detach a live last-workspace mirror without
    /// issuing the destructive `tmux kill-session` used by an explicit remote
    /// disconnect. The fake SSH executable records every argv element and treats
    /// the local ControlMaster exit as success, so this exercises the production
    /// close route without opening a network connection.
    @Test func socketCloseOfLiveLastMirrorDetachesWithoutKillingSession() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-close-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("ssh.log")
        let sshURL = root.appendingPathComponent("ssh")
        try writeExecutable(
            at: sshURL,
            contents: """
            #!/bin/sh
            for arg in "$@"; do
              printf 'ARG=%s\\n' "$arg" >> "${CMUX_PR7264_SSH_LOG:?}"
            done
            exit 0
            """
        )
        let previousSSH = environmentValue(for: sshOverrideKey)
        let previousLog = environmentValue(for: sshLogKey)
        setenv(sshOverrideKey, sshURL.path, 1)
        setenv(sshLogKey, logURL.path, 1)
        defer {
            restoreEnvironment(sshOverrideKey, previousValue: previousSSH)
            restoreEnvironment(sshLogKey, previousValue: previousLog)
        }

        let harness = try Harness()
        defer { harness.tearDown() }
        let host = RemoteTmuxHost(destination: "close-\(UUID().uuidString)@example.test")
        let connection = RemoteTmuxControlConnection(host: host, sessionName: "dev")
        let controller = harness.appDelegate.remoteTmuxController
        defer {
            if controller.sessionMirror(host: host, sessionName: "dev") != nil {
                controller.detach(host: host, sessionName: "dev")
            }
        }
        controller.cacheConnection(connection)
        #expect(try controller.mirrorSession(host: host, sessionName: "dev", into: harness.manager))
        let mirrorWorkspace = try #require(harness.manager.tabs.first(where: { $0.isRemoteTmuxMirror }))
        let keepWorkspaceOpenKey = "closeWorkspaceOnLastSurfaceShortcut"
        let previousKeepWorkspaceOpen = UserDefaults.standard.object(forKey: keepWorkspaceOpenKey)
        UserDefaults.standard.set(false, forKey: keepWorkspaceOpenKey)
        defer {
            if let previousKeepWorkspaceOpen {
                UserDefaults.standard.set(previousKeepWorkspaceOpen, forKey: keepWorkspaceOpenKey)
            } else {
                UserDefaults.standard.removeObject(forKey: keepWorkspaceOpenKey)
            }
        }
        let mirrorPanelID = try #require(mirrorWorkspace.focusedPanelId)
        let mirrorSurfaceID = try #require(mirrorWorkspace.surfaceIdFromPanelId(mirrorPanelID))
        mirrorWorkspace.markTabCloseButtonClose(surfaceId: mirrorSurfaceID)
        #expect(!mirrorWorkspace.markRemoteTmuxWorkspaceCloseAfterWindowCloseIfNeeded(
            surfaceId: mirrorSurfaceID,
            tabStripClose: true,
            tabCloseButton: true
        ))
        harness.manager.closeWorkspace(harness.workspace, recordHistory: false)
        #expect(harness.manager.tabs.map(\.id) == [mirrorWorkspace.id])
        #expect(!connection.exited)

        let resolution = TerminalController.shared.controlCloseWorkspace(
            routing: ControlRoutingSelectors(
                hasWindowIDParam: true,
                windowID: harness.windowId,
                groupID: nil,
                workspaceID: mirrorWorkspace.id,
                surfaceID: nil,
                paneID: nil
            ),
            workspaceID: mirrorWorkspace.id,
            force: false
        )

        #expect(resolution == .resolved(windowID: harness.windowId))
        let log = try await waitForSSHArgument("exit", at: logURL)
        #expect(!log.contains("kill-session"), Comment(rawValue: log))
        #expect(controller.sessionMirror(host: host, sessionName: "dev") == nil)
        #expect(connection.exited)
    }

    /// Explicit detach of a mirror opened in its own window must close that
    /// window when the mirror is its final workspace. Leaving a replacement
    /// local workspace here strands the blank `--new-window` shell and makes a
    /// subsequent socket `close-window` appear to succeed without removing the
    /// observed window (#7992).
    @Test func explicitDetachOfDedicatedLastMirrorClosesOwningWindow() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-explicit-detach-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("ssh.log")
        let sshURL = root.appendingPathComponent("ssh")
        try writeExecutable(
            at: sshURL,
            contents: """
            #!/bin/sh
            for arg in "$@"; do
              printf 'ARG=%s\\n' "$arg" >> "${CMUX_PR7264_SSH_LOG:?}"
            done
            exit 0
            """
        )
        let previousSSH = environmentValue(for: sshOverrideKey)
        let previousLog = environmentValue(for: sshLogKey)
        setenv(sshOverrideKey, sshURL.path, 1)
        setenv(sshLogKey, logURL.path, 1)
        defer {
            restoreEnvironment(sshOverrideKey, previousValue: previousSSH)
            restoreEnvironment(sshLogKey, previousValue: previousLog)
        }

        let harness = try Harness()
        defer { harness.tearDown() }
        let host = RemoteTmuxHost(destination: "explicit-detach-\(UUID().uuidString)@example.test")
        let connection = RemoteTmuxControlConnection(host: host, sessionName: "dev")
        let controller = harness.controller
        controller.cacheConnection(connection)
        #expect(try controller.mirrorSession(host: host, sessionName: "dev", into: harness.manager))
        let mirrorWorkspace = try #require(harness.manager.tabs.first(where: { $0.isRemoteTmuxMirror }))
        harness.manager.closeWorkspace(harness.workspace, recordHistory: false)
        #expect(harness.manager.tabs.map(\.id) == [mirrorWorkspace.id])
        let owningWindow = try #require(harness.appDelegate.mainWindow(for: harness.windowId))
        var didCloseOwningWindow = false
        let closeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: owningWindow,
            queue: nil
        ) { _ in
            didCloseOwningWindow = true
        }
        defer { NotificationCenter.default.removeObserver(closeObserver) }

        controller.detach(host: host, sessionName: "dev")

        _ = try await waitForSSHArgument("exit", at: logURL)
        #expect(controller.sessionMirror(host: host, sessionName: "dev") == nil)
        #expect(connection.exited)
        #expect(didCloseOwningWindow)
        #expect(!owningWindow.isVisible)
        #expect(!harness.appDelegate.listMainWindowSummaries().contains {
            $0.windowId == harness.windowId
        })
        #expect(harness.appDelegate.recoverableMainWindowRoute(windowId: harness.windowId) == nil)
    }

    /// A second `--new-window` gathers the host's mirrors into the new window. A window that
    /// held nothing else has no reason to stay: emptied, it recovers by opening a fresh local
    /// shell, and the user is left with a blank window they did not ask for.
    @Test func consolidatingMirrorsClosesAWindowThatHeldNothingElse() throws {
        // The cleanup detach runs ssh to close its master; `true` stands in for it.
        let previousSSH = environmentValue(for: sshOverrideKey)
        setenv(sshOverrideKey, "/usr/bin/true", 1)
        defer { restoreEnvironment(sshOverrideKey, previousValue: previousSSH) }
        let source = try Harness()
        defer { source.tearDown() }
        let target = try Harness()
        defer { target.tearDown() }
        let host = RemoteTmuxHost(destination: "consolidate-\(UUID().uuidString)@example.test")
        let controller = source.controller
        controller.cacheConnection(RemoteTmuxControlConnection(host: host, sessionName: "dev"))
        defer {
            if controller.sessionMirror(host: host, sessionName: "dev") != nil {
                controller.detach(host: host, sessionName: "dev")
            }
        }
        #expect(try controller.mirrorSession(host: host, sessionName: "dev", into: source.manager))
        let mirrorWorkspace = try #require(source.manager.tabs.first(where: { $0.isRemoteTmuxMirror }))
        source.manager.closeWorkspace(source.workspace, recordHistory: false)
        #expect(source.manager.tabs.map(\.id) == [mirrorWorkspace.id])

        controller.moveExistingMirrors(for: host, into: target.manager)

        #expect(target.manager.tabs.contains { $0.id == mirrorWorkspace.id })
        #expect(
            !source.appDelegate.listMainWindowSummaries().contains { $0.windowId == source.windowId },
            "the emptied window stayed open with \(source.manager.tabs.count) replacement workspace(s)"
        )
    }

    /// The window's Dock holds terminals and browsers that belong to no workspace. Closing the
    /// window closes them, so a window whose workspaces were all mirrors stays open while its
    /// Dock has panels.
    @Test func consolidatingMirrorsKeepsAWindowWhoseDockHasPanels() throws {
        // The cleanup detach runs ssh to close its master; `true` stands in for it.
        let previousSSH = environmentValue(for: sshOverrideKey)
        setenv(sshOverrideKey, "/usr/bin/true", 1)
        defer { restoreEnvironment(sshOverrideKey, previousValue: previousSSH) }
        let source = try Harness()
        defer { source.tearDown() }
        let target = try Harness()
        defer { target.tearDown() }
        let host = RemoteTmuxHost(destination: "consolidate-\(UUID().uuidString)@example.test")
        let controller = source.controller
        controller.cacheConnection(RemoteTmuxControlConnection(host: host, sessionName: "dev"))
        defer {
            if controller.sessionMirror(host: host, sessionName: "dev") != nil {
                controller.detach(host: host, sessionName: "dev")
            }
        }
        #expect(try controller.mirrorSession(host: host, sessionName: "dev", into: source.manager))
        let mirrorWorkspace = try #require(source.manager.tabs.first(where: { $0.isRemoteTmuxMirror }))
        source.manager.closeWorkspace(source.workspace, recordHistory: false)
        #expect(source.manager.tabs.map(\.id) == [mirrorWorkspace.id])
        let dock = source.appDelegate.windowDock(forWindowId: source.windowId)
        let dockPanel = TerminalPanel(workspaceId: dock.workspaceId, runtimeSpawnPolicy: .pacedSessionRestore)
        dock.panels[dockPanel.id] = dockPanel

        controller.moveExistingMirrors(for: host, into: target.manager)

        #expect(target.manager.tabs.contains { $0.id == mirrorWorkspace.id })
        #expect(
            source.appDelegate.listMainWindowSummaries().contains { $0.windowId == source.windowId },
            "the window closed while its Dock still held a terminal"
        )
        #expect(!dock.isRetired)
        #expect(dock.panels[dockPanel.id] != nil)
    }

    /// A window with workspaces of its own keeps them, and gains nothing, when the host's
    /// mirrors move out.
    @Test func consolidatingMirrorsLeavesAWindowWithOtherWorkspacesAlone() throws {
        // The cleanup detach runs ssh to close its master; `true` stands in for it.
        let previousSSH = environmentValue(for: sshOverrideKey)
        setenv(sshOverrideKey, "/usr/bin/true", 1)
        defer { restoreEnvironment(sshOverrideKey, previousValue: previousSSH) }
        let source = try Harness()
        defer { source.tearDown() }
        let target = try Harness()
        defer { target.tearDown() }
        let host = RemoteTmuxHost(destination: "consolidate-\(UUID().uuidString)@example.test")
        let controller = source.controller
        controller.cacheConnection(RemoteTmuxControlConnection(host: host, sessionName: "dev"))
        defer {
            if controller.sessionMirror(host: host, sessionName: "dev") != nil {
                controller.detach(host: host, sessionName: "dev")
            }
        }
        #expect(try controller.mirrorSession(host: host, sessionName: "dev", into: source.manager))

        controller.moveExistingMirrors(for: host, into: target.manager)

        #expect(source.appDelegate.listMainWindowSummaries().contains { $0.windowId == source.windowId })
        #expect(source.manager.tabs.map(\.id) == [source.workspace.id])
    }

    /// A remote session ending removes its dead mirror but preserves the owning
    /// window with a fresh local workspace. Only explicit detach closes a
    /// dedicated final-mirror window.
    @Test func remoteSessionEndOfDedicatedLastMirrorKeepsOwningWindowUsable() throws {
        let harness = try Harness()
        defer { harness.tearDown() }
        let host = RemoteTmuxHost(destination: "remote-end-\(UUID().uuidString)@example.test")
        let connection = RemoteTmuxControlConnection(host: host, sessionName: "dev")
        let controller = harness.controller
        controller.cacheConnection(connection)
        #expect(try controller.mirrorSession(host: host, sessionName: "dev", into: harness.manager))
        let mirrorWorkspace = try #require(harness.manager.tabs.first(where: { $0.isRemoteTmuxMirror }))
        harness.manager.closeWorkspace(harness.workspace, recordHistory: false)
        let owningWindow = try #require(harness.appDelegate.mainWindow(for: harness.windowId))

        controller.handleSessionEndedRemotely(host: host, sessionName: "dev", workspaceId: mirrorWorkspace.id)

        #expect(connection.exited)
        #expect(controller.sessionMirror(host: host, sessionName: "dev") == nil)
        #expect(harness.appDelegate.mainWindow(for: harness.windowId) === owningWindow)
        #expect(owningWindow.isVisible)
        #expect(harness.manager.tabs.count == 1)
        #expect(harness.manager.tabs.allSatisfy { !$0.isRemoteTmuxMirror })
        #expect(!harness.manager.tabs.contains { $0.id == mirrorWorkspace.id })
    }

    /// The ordinary non-last tab-close route shares the same detach contract as
    /// socket/window close: removing the mirror from a mixed local window must
    /// stop its control client without issuing `tmux kill-session`.
    @Test func ordinaryCloseOfLiveMirrorDetachesWithoutKillingSession() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-tab-close-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let logURL = root.appendingPathComponent("ssh.log")
        let sshURL = root.appendingPathComponent("ssh")
        try writeExecutable(
            at: sshURL,
            contents: """
            #!/bin/sh
            for arg in "$@"; do
              printf 'ARG=%s\\n' "$arg" >> "${CMUX_PR7264_SSH_LOG:?}"
            done
            exit 0
            """
        )
        let previousSSH = environmentValue(for: sshOverrideKey)
        let previousLog = environmentValue(for: sshLogKey)
        setenv(sshOverrideKey, sshURL.path, 1)
        setenv(sshLogKey, logURL.path, 1)
        defer {
            restoreEnvironment(sshOverrideKey, previousValue: previousSSH)
            restoreEnvironment(sshLogKey, previousValue: previousLog)
        }

        // This route is model-only: mounting the workspaces in a real window
        // realizes Ghostty renderers that are unrelated to the close contract
        // and can still be drawing while the fixture frees their surfaces.
        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = previousAppDelegate }
        let manager = TabManager()
        let localWorkspace = try #require(manager.selectedWorkspace)
        let host = RemoteTmuxHost(destination: "tab-close-\(UUID().uuidString)@example.test")
        let connection = RemoteTmuxControlConnection(host: host, sessionName: "dev")
        let controller = appDelegate.remoteTmuxController
        defer {
            // Always remove the cached connection, including when setup fails
            // before the mirror workspace is registered.
            controller.detach(host: host, sessionName: "dev")
        }
        controller.cacheConnection(connection)
        #expect(try controller.mirrorSession(host: host, sessionName: "dev", into: manager))
        let mirrorWorkspace = try #require(manager.tabs.first(where: { $0.isRemoteTmuxMirror }))
        #expect(manager.tabs.count == 2)

        manager.closeWorkspace(mirrorWorkspace, recordHistory: false)

        let log = try await waitForSSHArgument("exit", at: logURL)
        #expect(!log.contains("kill-session"), Comment(rawValue: log))
        #expect(manager.tabs.map(\.id) == [localWorkspace.id])
        #expect(controller.sessionMirror(host: host, sessionName: "dev") == nil)
        #expect(connection.exited)
    }

    @Test func windowCreationFailureUsesLocalErrorMessage() {
        let message = RemoteTmuxError.windowCreationFailed.message

        #expect(message == String(
            localized: "remoteTmux.error.windowCreationFailed",
            defaultValue: "cmux could not create a new window"
        ))
        #expect(!message.localizedCaseInsensitiveContains("host unreachable"))
    }

    fileprivate func writeExecutable(at url: URL, contents: String) throws {
        try contents.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }

    fileprivate func environmentValue(for key: String) -> String? {
        getenv(key).map { String(cString: $0) }
    }

    fileprivate func restoreEnvironment(_ key: String, previousValue: String?) {
        if let previousValue {
            setenv(key, previousValue, 1)
        } else {
            unsetenv(key)
        }
    }

    /// Turns the remote tmux beta on and the multiplexer beta off, and returns a closure that puts
    /// both back.
    ///
    /// The socket tests that use this mirror through the per-session transport: a cached control
    /// connection plus one-shot discovery over an injected ssh. With the multiplexer on,
    /// `attachHost` opens the shared view stream instead, which uses neither, and the request fails
    /// with "tmux session ... was not found". The app host imports ~/.config/cmux/cmux.json into
    /// its defaults, so leaving the flag unset made these tests fail for anyone who turned the
    /// multiplexer on there. An explicit value here wins over the imported one.
    fileprivate func pinPerSessionRemoteTmux() -> () -> Void {
        let betaFeatures = SettingCatalog().betaFeatures
        let pinned = [
            (betaFeatures.remoteTmux.userDefaultsKey, true),
            (betaFeatures.remoteTmuxMultiplexer.userDefaultsKey, false),
        ]
        let previous = pinned.map { UserDefaults.standard.object(forKey: $0.0) }
        for (key, value) in pinned {
            UserDefaults.standard.set(value, forKey: key)
        }
        return {
            for ((key, _), value) in zip(pinned, previous) {
                if let value {
                    UserDefaults.standard.set(value, forKey: key)
                } else {
                    UserDefaults.standard.removeObject(forKey: key)
                }
            }
        }
    }

    private func waitForSSHArgument(_ argument: String, at logURL: URL) async throws -> String {
        for _ in 0..<200 {
            let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
            if log.split(separator: "\n").contains(Substring("ARG=\(argument)")) {
                return log
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        Issue.record("Timed out waiting for fake SSH argument '\(argument)': \(log)")
        return log
    }

    @MainActor
    fileprivate struct Harness {
        let appDelegate: AppDelegate
        let windowId: UUID
        let manager: TabManager
        let workspace: Workspace
        // Chief Home would be a second workspace in this window, so it would
        // never hold only its mirror.
        private let chiefHomeOff: ChiefHomeOffForTesting
        var controller: RemoteTmuxController { appDelegate.remoteTmuxController }

        init() throws {
            appDelegate = try #require(AppDelegate.shared)
            chiefHomeOff = ChiefHomeOffForTesting()
            windowId = appDelegate.createMainWindow()
            manager = try #require(appDelegate.tabManagerFor(windowId: windowId))
            workspace = try #require(manager.selectedWorkspace)
        }

        func tearDown() {
            workspace.isRemoteTmuxMirror = false
            // Clear any marker so it can't leak into another serialized test.
            controller.consumeKillSessionsOnWindowClose(windowId: windowId)
            closeWindow(windowId)
            chiefHomeOff.restore()
        }

        func cacheConnection(host: RemoteTmuxHost, session: String) {
            controller.cacheConnection(RemoteTmuxControlConnection(host: host, sessionName: session))
        }

        func closeWindow(_ id: UUID) {
            let identifier = "cmux.main.\(id.uuidString)"
            if let manager = appDelegate.tabManagerFor(windowId: id) {
                manager.tabs.forEach { $0.teardownAllPanels() }
            }
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == identifier }) {
                appDelegate.suppressClosedWindowHistoryForTesting(windowId: id)
                window.close()
            }
            appDelegate.forgetRecoverableMainWindowRoute(windowId: id)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
    }
}

/// Run focus-neutral window creation in a fresh app host. The close/detach
/// cases exercise native renderer teardown; sharing their process can crash
/// before this test reaches its routing assertions. CI invokes this suite
/// separately and still requires successful execution of the original test.
@MainActor
@Suite(.serialized, .exclusiveAppContext) struct RemoteTmuxMirrorFocusPolicyTests {
    /// A direct socket caller must opt into focus. The CLI supplies an explicit
    /// `activate` value, but a raw `remote.tmux.window` request with no such field
    /// must leave the caller's current cmux window active.
    @Test func dedicatedWindowSocketDefaultsToFocusNeutral() async throws {
        let support = RemoteTmuxMirrorCloseDetachTests()
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-focus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sshURL = root.appendingPathComponent("ssh")
        try support.writeExecutable(
            at: sshURL,
            contents: """
            #!/bin/sh
            case "$*" in
              *display-message*) printf '3.4\\n' ;;
              *list-sessions*) printf '$1:1:0:1:one\\n' ;;
            esac
            exit 0
            """
        )
        let restoreBetaFlags = support.pinPerSessionRemoteTmux()
        defer { restoreBetaFlags() }

        let harness = try RemoteTmuxMirrorCloseDetachTests.Harness()
        var targetWindowID: UUID?
        defer {
            if let targetWindowID { harness.closeWindow(targetWindowID) }
            harness.tearDown()
        }
        let host = RemoteTmuxHost(destination: "focus-\(UUID().uuidString)@example.test")
        // Ghostty retains its startup environment buffer. Calling setenv after
        // initialization can invalidate that buffer before this test's new
        // window creates a native terminal. Inject only this host's transport.
        let transport = RemoteTmuxSSHTransport(
            host: host,
            sshExecutablePath: sshURL.path
        )
        harness.controller.transportRegistry.transports[host.connectionHash] = transport
        #expect(harness.controller.transport(for: host) === transport)
        defer { harness.controller.detach(host: host, sessionName: "one") }
        harness.cacheConnection(host: host, session: "one")
        #expect(harness.appDelegate.focusMainWindow(windowId: harness.windowId))
        #expect(harness.appDelegate.tabManager === harness.manager)
        #expect(TerminalController.shared.activeTabManagerForCallerNotification() === harness.manager)
        let focusedBefore = try #require(
            TerminalController.shared.v2Identify(params: [:])["focused"] as? [String: Any]
        )
        let windowIDBefore = try #require(focusedBefore["window_id"] as? String)
        let workspaceIDBefore = try #require(focusedBefore["workspace_id"] as? String)
        let paneIDBefore = try #require(focusedBefore["pane_id"] as? String)
        let surfaceIDBefore = try #require(focusedBefore["surface_id"] as? String)

        let responseText = await Task.detached {
            TerminalController.shared.v2RemoteTmuxWindow(
                id: 1,
                params: ["host": host.destination]
            )
        }.value
        let responseData = try #require(responseText.data(using: .utf8))
        let response = try #require(JSONSerialization.jsonObject(with: responseData) as? [String: Any])
        let result = try #require(response["result"] as? [String: Any])
        targetWindowID = try #require(
            (result["window_id"] as? String).flatMap(UUID.init(uuidString:))
        )

        #expect(harness.appDelegate.tabManager === harness.manager)
        #expect(TerminalController.shared.activeTabManagerForCallerNotification() === harness.manager)
        let focusedAfter = try #require(
            TerminalController.shared.v2Identify(params: [:])["focused"] as? [String: Any]
        )
        #expect(focusedAfter["window_id"] as? String == windowIDBefore)
        #expect(focusedAfter["workspace_id"] as? String == workspaceIDBefore)
        #expect(focusedAfter["pane_id"] as? String == paneIDBefore)
        #expect(focusedAfter["surface_id"] as? String == surfaceIDBefore)
    }
}

/// A named et server mirrors end to end through `remote.tmux.mirror` and `remote.tmux.window`
/// (#15022): the handler builds the socket-named host, discovery runs `tmux -L alpha …` over the
/// one-shot ssh lane, and the session becomes a workspace keyed by that endpoint. The cached
/// control connection keeps the et control stream off the network, as the focus-policy test
/// above does for ssh. `remote.tmux.attach` has no positive case here: it waits for the control
/// stream to report connected, which a cached connection without a process never does.
@MainActor
@Suite(.serialized, .exclusiveAppContext) struct RemoteTmuxSocketNameWindowMirrorTests {
    @Test(arguments: ["remote.tmux.mirror", "remote.tmux.window"])
    func namedETServerMirrorsThroughTheHandler(method: String) async throws {
        let support = RemoteTmuxMirrorCloseDetachTests()
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("remote-tmux-socket-name-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let sshURL = root.appendingPathComponent("ssh")
        let callsURL = root.appendingPathComponent("calls.log")
        try support.writeExecutable(
            at: sshURL,
            contents: """
            #!/bin/sh
            printf '%s\\n' "$*" >> '\(callsURL.path)'
            case "$*" in
              *display-message*) printf '3.4\\n' ;;
              *list-sessions*) printf '$1:1:0:1:one\\n' ;;
            esac
            exit 0
            """
        )
        let restoreBetaFlags = support.pinPerSessionRemoteTmux()
        defer { restoreBetaFlags() }

        let harness = try RemoteTmuxMirrorCloseDetachTests.Harness()
        var targetWindowID: UUID?
        defer {
            if let targetWindowID, targetWindowID != harness.windowId { harness.closeWindow(targetWindowID) }
            harness.tearDown()
        }
        let destination = "socket-\(UUID().uuidString)@example.test"
        let host = RemoteTmuxHost(destination: destination, transport: .et, socketName: "alpha")
        // Discovery for an et host still rides ssh; inject only this endpoint's transport.
        let transport = RemoteTmuxSSHTransport(host: host, sshExecutablePath: sshURL.path)
        harness.controller.transportRegistry.transports[host.connectionHash] = transport
        #expect(harness.controller.transport(for: host) === transport)
        defer { harness.controller.detach(host: host, sessionName: "one") }
        harness.cacheConnection(host: host, session: "one")

        // `mirror` is aimed at the harness window; `window` opens a dedicated one.
        var params: [String: Any] = [
            "host": destination, "transport": "et", "socket_name": "alpha", "session": "one",
        ]
        if method == "remote.tmux.mirror" { params["window_id"] = harness.windowId.uuidString }
        let requestData = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
        ])
        let request = try #require(String(data: requestData, encoding: .utf8))
        let responseText = await Task.detached {
            TerminalController.shared.handleSocketLine(request)
        }.value
        let responseData = try #require(responseText.data(using: .utf8))
        let response = try #require(JSONSerialization.jsonObject(with: responseData) as? [String: Any])
        let result = try #require(response["result"] as? [String: Any], "\(method): \(responseText)")
        #expect(result["mirrored"] as? Bool == true)
        #expect((result["workspace_ids"] as? [String])?.count == 1)
        targetWindowID = try #require(
            (result["window_id"] as? String).flatMap(UUID.init(uuidString:))
        )
        if method == "remote.tmux.mirror" {
            #expect(targetWindowID == harness.windowId)
        } else {
            #expect(targetWindowID != harness.windowId)
        }

        // Every tmux command discovery ran carried the socket flag.
        let calls = try String(contentsOf: callsURL, encoding: .utf8)
            .split(separator: "\n")
            .filter { $0.contains("list-sessions") || $0.contains("display-message") }
        #expect(!calls.isEmpty, "discovery ran no tmux command")
        #expect(calls.allSatisfy { $0.contains("'-L' 'alpha'") }, "\(calls)")

        // The mirror belongs to the socket-named endpoint, not to the host's default server.
        #expect(harness.controller.sessionMirror(host: host, sessionName: "one") != nil)
        let defaultServer = RemoteTmuxHost(destination: destination, transport: .et)
        #expect(harness.controller.sessionMirror(host: defaultServer, sessionName: "one") == nil)
    }
}

/// Keeps the multi-window placement regression in its own app-host suite. It
/// creates three native windows and several Ghostty-backed panels; running it
/// after the close-path cases can retain renderer teardown work on headless CI
/// runners and crash before the topology assertions execute.
@MainActor
@Suite(.serialized, .exclusiveAppContext) struct RemoteTmuxMirrorDedicatedPlacementTests {
    /// `--new-window` must consolidate every mirror for the host even when the
    /// Move Workspace action previously distributed those mirrors across several
    /// Cached control connections keep this test network-free. Source managers
    /// are deliberately windowless: the regression is about workspace ownership
    /// and must not require a Ghostty renderer or AppKit window to be created.
    @Test func dedicatedWindowConsolidatesMirrorsFromEverySourceWindow() throws {
        let originalAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        let controller = RemoteTmuxController()
        let sourceManagerA = TabManager(autoWelcomeIfNeeded: false, createInitialWorkspace: false)
        let sourceManagerB = TabManager(autoWelcomeIfNeeded: false, createInitialWorkspace: false)
        let targetManager = TabManager(autoWelcomeIfNeeded: false, createInitialWorkspace: false)
        let sourceWindowA = appDelegate.registerMainWindowContextForTesting(tabManager: sourceManagerA)
        let sourceWindowB = appDelegate.registerMainWindowContextForTesting(tabManager: sourceManagerB)
        let targetWindow = appDelegate.registerMainWindowContextForTesting(tabManager: targetManager)
        defer {
            for mirror in controller.sessionMirrors.values {
                mirror.detachObserver()
            }
            for key in Array(controller.sessionMirrors.keys) {
                _ = controller.removeSessionMirror(forKey: key)
            }
            controller.detachAll()
            appDelegate.unregisterMainWindowContextForTesting(windowId: targetWindow)
            appDelegate.unregisterMainWindowContextForTesting(windowId: sourceWindowB)
            appDelegate.unregisterMainWindowContextForTesting(windowId: sourceWindowA)
            AppDelegate.shared = originalAppDelegate
        }

        let host = RemoteTmuxHost(destination: "placement-\(UUID().uuidString)@example.test")
        let one = RemoteTmuxControlConnection(host: host, sessionName: "one")
        let two = RemoteTmuxControlConnection(host: host, sessionName: "two")
        controller.cacheConnection(one)
        controller.cacheConnection(two)
        #expect(try controller.mirrorSession(host: host, sessionName: "one", into: sourceManagerA))
        #expect(try controller.mirrorSession(host: host, sessionName: "two", into: sourceManagerB))

        let oneWorkspace = try #require(sourceManagerA.tabs.first(where: { $0.isRemoteTmuxMirror }))
        let twoWorkspace = try #require(sourceManagerB.tabs.first(where: { $0.isRemoteTmuxMirror }))
        controller.moveExistingMirrors(for: host, into: targetManager)

        #expect(Set(targetManager.tabs.map(\.id)) == Set([oneWorkspace.id, twoWorkspace.id]))
        #expect(targetManager.tabs.allSatisfy { $0.isRemoteTmuxMirror })
        #expect(sourceManagerA.tabs.allSatisfy { !$0.isRemoteTmuxMirror })
        #expect(sourceManagerB.tabs.allSatisfy { !$0.isRemoteTmuxMirror })
        #expect(one.exited == false)
        #expect(two.exited == false)
    }
}
