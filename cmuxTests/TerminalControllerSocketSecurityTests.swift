import AppKit
import CmuxCore
import CmuxControlSocket
import Darwin
import Foundation
import Testing
import CmuxTerminal
import struct CmuxSettings.IntegrationsCatalogSection
#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

private func testComment(_ message: @autoclosure () -> String) -> Comment? {
    let value = message()
    return value.isEmpty ? nil : Comment(rawValue: value)
}

private func XCTAssertEqual<T: Equatable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    do {
        let value1 = try expression1()
        let value2 = try expression2()
        #expect(value1 == value2, testComment(message()), sourceLocation: sourceLocation)
    } catch {
        Issue.record(error, sourceLocation: sourceLocation)
    }
}

private func XCTAssertEqual<T: FloatingPoint>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    accuracy: T,
    _ message: @autoclosure () -> String = "",
    file _: StaticString = #filePath,
    line _: UInt = #line,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    do {
        let value1 = try expression1()
        let value2 = try expression2()
        #expect(
            abs(value1 - value2) <= accuracy,
            testComment(message()),
            sourceLocation: sourceLocation
        )
    } catch {
        Issue.record(error, sourceLocation: sourceLocation)
    }
}

private func XCTAssertNotEqual<T: Equatable>(
    _ expression1: @autoclosure () throws -> T,
    _ expression2: @autoclosure () throws -> T,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    do {
        let value1 = try expression1()
        let value2 = try expression2()
        #expect(value1 != value2, testComment(message()), sourceLocation: sourceLocation)
    } catch {
        Issue.record(error, sourceLocation: sourceLocation)
    }
}

private func XCTAssertTrue(
    _ expression: @autoclosure () throws -> Bool,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    do {
        #expect(try expression(), testComment(message()), sourceLocation: sourceLocation)
    } catch {
        Issue.record(error, sourceLocation: sourceLocation)
    }
}

private func XCTAssertFalse(
    _ expression: @autoclosure () throws -> Bool,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    do {
        let value = try expression()
        #expect(!value, testComment(message()), sourceLocation: sourceLocation)
    } catch {
        Issue.record(error, sourceLocation: sourceLocation)
    }
}

private func XCTAssertNil<T>(
    _ expression: @autoclosure () throws -> T?,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    do {
        #expect(try expression() == nil, testComment(message()), sourceLocation: sourceLocation)
    } catch {
        Issue.record(error, sourceLocation: sourceLocation)
    }
}

private func XCTUnwrap<T>(
    _ expression: @autoclosure () throws -> T?,
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    sourceLocation: SourceLocation = #_sourceLocation
) throws -> T {
    let value = try expression()
    return try #require(value, testComment(message()), sourceLocation: sourceLocation)
}

private func XCTFail(
    _ message: @autoclosure () -> String = "",
    file: StaticString = #filePath,
    line: UInt = #line,
    sourceLocation: SourceLocation = #_sourceLocation
) {
    Issue.record(Comment(rawValue: message()), sourceLocation: sourceLocation)
}

@MainActor
private final class SocketSurfaceSelectionPanel: Panel {
    let id = UUID()
    let stableSurfaceIdentity = PanelStableSurfaceIdentity()
    let panelType: PanelType = .filePreview
    let displayTitle = "Selection fixture"
    let selection: SurfaceSelectionSnapshot

    init(selection: SurfaceSelectionSnapshot) {
        self.selection = selection
    }

    func close() {}
    func focus() {}
    func unfocus() {}
    func triggerFlash(reason: WorkspaceAttentionFlashReason) {}

    func readSurfaceSelection() async -> SurfaceSelectionReadResult {
        .snapshot(selection)
    }
}

@MainActor
@Suite(.serialized)
final class TerminalControllerSocketSecurityTests {
    private var teardownBlocks: [() -> Void] = []

    @Test func browserDownloadQueueKeepsCompletionAfterPromptReadyEvent() {
        let controller = TerminalController.shared
        let surfaceId = UUID()
        controller.cleanupSurfaceState(surfaceIds: [surfaceId])
        defer { controller.cleanupSurfaceState(surfaceIds: [surfaceId]) }

        recordDownloadEvent("started", id: "download-1", surfaceId: surfaceId)
        recordDownloadEvent("ready_to_save", id: "download-1", surfaceId: surfaceId)

        let returned = controller.v2PopBrowserDownloadEvent(surfaceId: surfaceId)
        XCTAssertEqual(returned?["type"] as? String, "ready_to_save")
        recordDownloadEvent("ready_to_save", id: "download-1", surfaceId: surfaceId)
        XCTAssertNil(controller.v2PopBrowserDownloadEvent(surfaceId: surfaceId))
        recordDownloadEvent("saved", id: "download-1", surfaceId: surfaceId, path: "/tmp/report.csv")
        for index in 0...140 { recordDownloadEvent("started", id: "started-\(index)", surfaceId: surfaceId) }
        let saved = controller.v2PopBrowserDownloadEvent(surfaceId: surfaceId); XCTAssertEqual(saved?["type"] as? String, "saved")
        XCTAssertEqual(saved?["path"] as? String, "/tmp/report.csv")
        XCTAssertNil(controller.v2PopBrowserDownloadEvent(surfaceId: surfaceId))
    }

    @Test func browserDownloadQueuePrefersPromptedCompletionWhenAlreadyClosed() {
        let controller = TerminalController.shared
        let surfaceId = UUID()
        controller.cleanupSurfaceState(surfaceIds: [surfaceId])
        defer { controller.cleanupSurfaceState(surfaceIds: [surfaceId]) }

        recordDownloadEvent("started", id: "download-closed", surfaceId: surfaceId)
        recordDownloadEvent("ready_to_save", id: "download-closed", surfaceId: surfaceId)
        recordDownloadEvent("saved", id: "download-closed", surfaceId: surfaceId, path: "/tmp/report.csv")

        let returned = controller.v2PopBrowserDownloadEvent(surfaceId: surfaceId)
        XCTAssertEqual(returned?["type"] as? String, "saved")
        XCTAssertEqual(returned?["path"] as? String, "/tmp/report.csv")
        XCTAssertNil(controller.v2PopBrowserDownloadEvent(surfaceId: surfaceId))
    }

    @Test func browserDownloadConsumedIDRegistryIsBounded() {
        let controller = TerminalController.shared
        let surfaceId = UUID()
        controller.cleanupSurfaceState(surfaceIds: [surfaceId])
        defer { controller.cleanupSurfaceState(surfaceIds: [surfaceId]) }

        let oldestID = "download-0"
        let newestID = "download-140"
        for index in 0...140 {
            controller.v2MarkBrowserDownloadEventConsumed(
                ["type": "saved", "download_id": "download-\(index)"],
                surfaceId: surfaceId
            )
        }

        recordDownloadEvent("saved", id: oldestID, surfaceId: surfaceId)

        let returned = controller.v2PopBrowserDownloadEvent(surfaceId: surfaceId)
        XCTAssertEqual(returned?["download_id"] as? String, oldestID)

        recordDownloadEvent("saved", id: newestID, surfaceId: surfaceId)

        XCTAssertNil(controller.v2PopBrowserDownloadEvent(surfaceId: surfaceId))
    }

    @Test func browserDownloadEventQueueIsBounded() {
        let controller = TerminalController.shared
        let surfaceId = UUID()
        controller.cleanupSurfaceState(surfaceIds: [surfaceId])
        defer { controller.cleanupSurfaceState(surfaceIds: [surfaceId]) }

        for index in 0...140 {
            recordDownloadEvent(
                "ready_to_save",
                id: "download-\(index)",
                surfaceId: surfaceId,
                filename: "report-\(index).csv"
            )
        }

        var returnedIDs: [String] = []
        while let event = controller.v2PopBrowserDownloadEvent(surfaceId: surfaceId) {
            if let downloadID = event["download_id"] as? String {
                returnedIDs.append(downloadID)
            }
        }

        XCTAssertEqual(returnedIDs.count, 128)
        XCTAssertEqual(returnedIDs.first, "download-13")
        XCTAssertEqual(returnedIDs.last, "download-140")
    }

    private func recordDownloadEvent(
        _ type: String,
        id: String,
        surfaceId: UUID,
        filename: String = "report.csv",
        path: String? = nil
    ) {
        var event: [String: Any] = ["type": type, "download_id": id, "filename": filename]
        if let path {
            event["path"] = path
        }
        TerminalController.shared.v2RecordBrowserDownloadEvent(surfaceId: surfaceId, event: event)
    }

    init() {
        TerminalController.shared.stop(cleanupDiscoveryState: true)
    }

    deinit {
        teardownBlocks.forEach { $0() }
    }

    private func makeSocketPath(_ name: String) -> String {
        let shortID = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)
        return URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("csec-\(name.prefix(4))-\(shortID).sock")
            .path
    }

    private func addTeardownBlock(_ block: @escaping () -> Void) {
        teardownBlocks.append(block)
    }

    @Test func testSocketPermissionsFollowAccessMode() throws {
        let tabManager = TabManager()

        let allowAllPath = makeSocketPath("allow-all")
        TerminalController.shared.start(
            tabManager: tabManager,
            socketPath: allowAllPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: allowAllPath)
        XCTAssertEqual(try socketMode(at: allowAllPath), 0o666)

        TerminalController.shared.stop(cleanupDiscoveryState: true)

        let restrictedPath = makeSocketPath("cmux-only")
        TerminalController.shared.start(
            tabManager: tabManager,
            socketPath: restrictedPath,
            accessMode: .cmuxOnly
        )
        try waitForSocket(at: restrictedPath)
        XCTAssertEqual(try socketMode(at: restrictedPath), 0o600)
    }

    @Test func testPasswordModeRejectsUnauthenticatedCommands() throws {
        let socketPath = makeSocketPath("password-mode")
        let tabManager = TabManager()

        TerminalController.shared.start(
            tabManager: tabManager,
            socketPath: socketPath,
            accessMode: .password
        )
        try waitForSocket(at: socketPath)

        let pingOnly = try sendCommands(["ping"], to: socketPath)
        XCTAssertEqual(pingOnly.count, 1)
        XCTAssertTrue(pingOnly[0].hasPrefix("ERROR:"))
        XCTAssertFalse(pingOnly[0].localizedCaseInsensitiveContains("PONG"))

        let wrongAuthThenPing = try sendCommands(
            ["auth not-the-password", "ping"],
            to: socketPath
        )
        XCTAssertEqual(wrongAuthThenPing.count, 2)
        XCTAssertTrue(wrongAuthThenPing[0].hasPrefix("ERROR:"))
        XCTAssertTrue(wrongAuthThenPing[1].hasPrefix("ERROR:"))
    }

    @Test func testSocketCommandPolicyDistinguishesFocusIntent() throws {
#if DEBUG
        let nonFocus = TerminalController.debugSocketCommandPolicySnapshot(
            commandKey: "ping",
            isV2: false
        )
        XCTAssertTrue(nonFocus.insideSuppressed)
        XCTAssertFalse(nonFocus.insideAllowsFocus)
        XCTAssertFalse(nonFocus.outsideSuppressed)
        XCTAssertFalse(nonFocus.outsideAllowsFocus)

        let focusV1 = TerminalController.debugSocketCommandPolicySnapshot(
            commandKey: "focus_window",
            isV2: false
        )
        XCTAssertTrue(focusV1.insideSuppressed)
        XCTAssertTrue(focusV1.insideAllowsFocus)
        XCTAssertFalse(focusV1.outsideSuppressed)

        let focusV2 = TerminalController.debugSocketCommandPolicySnapshot(
            commandKey: "workspace.select",
            isV2: true
        )
        XCTAssertTrue(focusV2.insideSuppressed)
        XCTAssertTrue(focusV2.insideAllowsFocus)
        XCTAssertFalse(focusV2.outsideSuppressed)

        let triggerFlash = TerminalController.debugSocketCommandPolicySnapshot(
            commandKey: "surface.trigger_flash",
            isV2: true
        )
        XCTAssertTrue(triggerFlash.insideSuppressed)
        XCTAssertFalse(triggerFlash.insideAllowsFocus)

        let simulateShortcut = TerminalController.debugSocketCommandPolicySnapshot(
            commandKey: "simulate_shortcut",
            isV2: false
        )
        XCTAssertTrue(simulateShortcut.insideSuppressed)
        XCTAssertFalse(simulateShortcut.insideAllowsFocus)

        let settingsOpen = TerminalController.debugSocketCommandPolicySnapshot(
            commandKey: "settings.open",
            isV2: true
        )
        XCTAssertTrue(settingsOpen.insideSuppressed)
        XCTAssertFalse(settingsOpen.insideAllowsFocus)

        let feedbackOpen = TerminalController.debugSocketCommandPolicySnapshot(
            commandKey: "feedback.open",
            isV2: true
        )
        XCTAssertTrue(feedbackOpen.insideSuppressed)
        XCTAssertFalse(feedbackOpen.insideAllowsFocus)

        let debugType = TerminalController.debugSocketCommandPolicySnapshot(
            commandKey: "debug.type",
            isV2: true
        )
        XCTAssertTrue(debugType.insideSuppressed)
        XCTAssertFalse(debugType.insideAllowsFocus)
#else
        return
#endif
    }

    @Test func testDebugTextBoxEndpointsRejectBlankSurfaceID() throws {
#if DEBUG
        TerminalController.shared.setActiveTabManager(TabManager())
        defer { TerminalController.shared.setActiveTabManager(nil) }

        let requests: [(method: String, params: [String: Any], id: Int)] = [
            ("debug.textbox.inline_fixture", ["surface_id": "   "], 1),
            ("debug.textbox.interact", ["surface_id": "   ", "action": "select"], 2)
        ]

        for request in requests {
            let payload: [String: Any] = [
                "jsonrpc": "2.0",
                "id": request.id,
                "method": request.method,
                "params": request.params
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let line = try XCTUnwrap(String(data: data, encoding: .utf8))
            let responseText = TerminalController.shared.handleSocketLine(line)
            let responseData = try XCTUnwrap(responseText.data(using: .utf8))
            let response = try XCTUnwrap(
                JSONSerialization.jsonObject(with: responseData) as? [String: Any],
                "Unexpected JSON-RPC response: \(responseText)"
            )
            XCTAssertEqual(response["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(response)")
            let error = try XCTUnwrap(response["error"] as? [String: Any])
            XCTAssertEqual(error["code"] as? String, "invalid_params")
            XCTAssertEqual(error["message"] as? String, "surface_id cannot be empty")
        }
#else
        return
#endif
    }

    @Test func testRemoteStatusPayloadOmitsSensitiveSSHConfiguration() {
        let tabManager = TabManager()
        let workspace = tabManager.addWorkspace(select: false, eagerLoadTerminal: false)

        workspace.configureRemoteConnection(
            .init(
                destination: "example.com",
                port: 2222,
                identityFile: "/Users/test/.ssh/id_ed25519",
                sshOptions: ["ControlMaster=auto", "ControlPersist=600"],
                localProxyPort: 1080,
                relayPort: 4444,
                relayID: "relay-id",
                relayToken: "relay-token",
                localSocketPath: "/tmp/cmux-test.sock",
                terminalStartupCommand: "ssh example.com"
            ),
            autoConnect: false
        )

        let payload = workspace.remoteStatusPayload()
        XCTAssertNil(payload["identity_file"])
        XCTAssertNil(payload["ssh_options"])
        XCTAssertEqual(payload["has_identity_file"] as? Bool, true)
        XCTAssertEqual(payload["has_ssh_options"] as? Bool, true)
    }

    @Test func testRemoteConfigureRejectsInvalidPersistentDaemonSlot() throws {
        let response = try handleV2Request(
            method: "workspace.remote.configure",
            params: [
                "workspace_id": UUID().uuidString,
                "transport": "ssh",
                "destination": "example.com",
                "persistent_daemon_slot": "../bad",
            ]
        )

        XCTAssertEqual(response["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(response)")
        let error = try XCTUnwrap(response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "invalid_params")
        XCTAssertEqual(
            error["message"] as? String,
            "persistent_daemon_slot must contain only letters, numbers, '.', '_' or '-'"
        )
    }

    @Test func testRemoteConfigureDefaultsPersistentDaemonSlotForBootstrapSSH() throws {
        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = previousAppDelegate }

        let manager = TabManager()
        let workspace = manager.addWorkspace(select: false, eagerLoadTerminal: false)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowId)
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        let response = try handleV2Request(
            method: "workspace.remote.configure",
            params: [
                "workspace_id": workspace.id.uuidString,
                "transport": "ssh",
                "destination": "example.com",
                "preserve_after_terminal_exit": true,
                "auto_connect": false,
            ]
        )

        XCTAssertEqual(response["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(response)")
        XCTAssertEqual(workspace.remoteConfiguration?.preserveAfterTerminalExit, true)
        XCTAssertEqual(
            workspace.remoteConfiguration?.persistentDaemonSlot,
            "ssh-\(workspace.id.uuidString.lowercased())"
        )
    }

    @Test func testRemoteConfigureDisablesPersistentPTYForMoshTerminal() throws {
        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = previousAppDelegate }

        let manager = TabManager()
        let workspace = manager.addWorkspace(select: false, eagerLoadTerminal: false)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowId)
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        let response = try handleV2Request(
            method: "workspace.remote.configure",
            params: [
                "workspace_id": workspace.id.uuidString,
                "transport": "ssh",
                "terminal_transport": "mosh",
                "terminal_profile": "tmux",
                "terminal_tmux_session": "agent-main",
                "destination": "example.com",
                "preserve_after_terminal_exit": true,
                "auto_connect": false,
            ]
        )

        #expect(response["ok"] as? Bool == true)
        let configuration = try #require(workspace.remoteConfiguration)
        #expect(configuration.terminalTransport == .mosh)
        #expect(configuration.terminalProfile.tmuxSessionName == "agent-main")
        #expect(!configuration.preserveAfterTerminalExit)
        #expect(configuration.persistentDaemonSlot == nil)
        let remotePayload = try #require(response["result"] as? [String: Any])
        let remote = try #require(remotePayload["remote"] as? [String: Any])
        #expect(remote["terminal_profile"] as? String == "tmux")
        #expect(remote["terminal_tmux_session"] as? String == "agent-main")
    }

    @Test func testRemoteConfigureDerivesAgentSocketPathFromForwardAgentOption() throws {
        let previousAgentSocketPath = getenv("SSH_AUTH_SOCK").map { String(cString: $0) }
        let agentSocketPath = try makeExistingAgentSocketPath()
        setenv("SSH_AUTH_SOCK", agentSocketPath, 1)
        defer {
            if let previousAgentSocketPath {
                setenv("SSH_AUTH_SOCK", previousAgentSocketPath, 1)
            } else {
                unsetenv("SSH_AUTH_SOCK")
            }
        }

        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = previousAppDelegate }

        let manager = TabManager()
        let workspace = manager.addWorkspace(select: false, eagerLoadTerminal: false)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowId)
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        let response = try handleV2Request(
            method: "workspace.remote.configure",
            params: [
                "workspace_id": workspace.id.uuidString,
                "transport": "ssh",
                "destination": "example.com",
                "ssh_options": ["ForwardAgent=yes"],
                "auto_connect": false,
            ]
        )

        XCTAssertEqual(response["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(response)")
        XCTAssertEqual(workspace.remoteConfiguration?.agentSocketPath, agentSocketPath)
        XCTAssertEqual(workspace.remoteConfiguration?.sshTerminalStartupEnvironment?["SSH_AUTH_SOCK"], agentSocketPath)
        XCTAssertEqual(workspace.remoteConfiguration?.sshProcessEnvironment?["SSH_AUTH_SOCK"], agentSocketPath)
    }

    @Test func testRemoteConfigureExplicitEmptyAgentSocketSuppressesForwardAgentFallback() throws {
        let previousAgentSocketPath = getenv("SSH_AUTH_SOCK").map { String(cString: $0) }
        let agentSocketPath = try makeExistingAgentSocketPath()
        setenv("SSH_AUTH_SOCK", agentSocketPath, 1)
        defer {
            if let previousAgentSocketPath {
                setenv("SSH_AUTH_SOCK", previousAgentSocketPath, 1)
            } else {
                unsetenv("SSH_AUTH_SOCK")
            }
        }

        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = previousAppDelegate }

        let manager = TabManager()
        let workspace = manager.addWorkspace(select: false, eagerLoadTerminal: false)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowId)
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        let response = try handleV2Request(
            method: "workspace.remote.configure",
            params: [
                "workspace_id": workspace.id.uuidString,
                "transport": "ssh",
                "destination": "example.com",
                "ssh_options": ["ForwardAgent=yes"],
                "ssh_auth_sock": "",
                "auto_connect": false,
            ]
        )

        XCTAssertEqual(response["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(response)")
        XCTAssertNil(workspace.remoteConfiguration?.agentSocketPath)
        XCTAssertNil(workspace.remoteConfiguration?.sshTerminalStartupEnvironment?["SSH_AUTH_SOCK"])
        XCTAssertNil(workspace.remoteConfiguration?.sshProcessEnvironment?["SSH_AUTH_SOCK"])
    }

    @Test func testRemoteConfigureUsesFirstForwardAgentOption() throws {
        let previousAgentSocketPath = getenv("SSH_AUTH_SOCK").map { String(cString: $0) }
        let agentSocketPath = try makeExistingAgentSocketPath()
        setenv("SSH_AUTH_SOCK", agentSocketPath, 1)
        defer {
            if let previousAgentSocketPath {
                setenv("SSH_AUTH_SOCK", previousAgentSocketPath, 1)
            } else {
                unsetenv("SSH_AUTH_SOCK")
            }
        }

        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = previousAppDelegate }

        let manager = TabManager()
        let workspace = manager.addWorkspace(select: false, eagerLoadTerminal: false)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowId)
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        let response = try handleV2Request(
            method: "workspace.remote.configure",
            params: [
                "workspace_id": workspace.id.uuidString,
                "transport": "ssh",
                "destination": "example.com",
                "ssh_options": ["ForwardAgent=yes", "ForwardAgent=no"],
                "auto_connect": false,
            ]
        )

        XCTAssertEqual(response["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(response)")
        XCTAssertEqual(workspace.remoteConfiguration?.agentSocketPath, agentSocketPath)
        XCTAssertEqual(workspace.remoteConfiguration?.sshTerminalStartupEnvironment?["SSH_AUTH_SOCK"], agentSocketPath)
        XCTAssertEqual(workspace.remoteConfiguration?.sshProcessEnvironment?["SSH_AUTH_SOCK"], agentSocketPath)
    }

    @Test func testRemoteConfigureRejectsPersistentDaemonSlotWithoutPreserve() throws {
        let response = try handleV2Request(
            method: "workspace.remote.configure",
            params: [
                "workspace_id": UUID().uuidString,
                "transport": "ssh",
                "destination": "example.com",
                "persistent_daemon_slot": "ssh-test-slot",
            ]
        )

        XCTAssertEqual(response["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(response)")
        let error = try XCTUnwrap(response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "invalid_params")
        XCTAssertEqual(
            error["message"] as? String,
            "preserve_after_terminal_exit is required when persistent_daemon_slot is set"
        )
    }

    @Test func testRemotePTYResizeRunsOnSocketWorker() async throws {
        let socketPath = makeSocketPath("pty-worker")
        let tabManager = TabManager()
        TerminalController.shared.start(
            tabManager: tabManager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let params: [String: Any] = [
            "workspace_id": UUID().uuidString,
            "session_id": "session",
            "attachment_id": "attachment",
            "attachment_token": "token",
            "cols": 100,
            "rows": 30,
        ]
        let requestLine = try makeV2RequestLine(
            method: "workspace.remote.pty_resize",
            params: params
        )

        let mainEnvelope = try decodeV2Envelope(TerminalController.shared.handleSocketLine(requestLine))
        let mainError = try XCTUnwrap(mainEnvelope["error"] as? [String: Any])
        XCTAssertEqual(mainError["code"] as? String, "invalid_dispatch")

        let workerEnvelope = try await sendV2RequestAsync(
            method: "workspace.remote.pty_resize",
            params: params,
            to: socketPath
        )
        let workerError = try XCTUnwrap(workerEnvelope["error"] as? [String: Any])
        XCTAssertNotEqual(workerError["code"] as? String, "invalid_dispatch")
        XCTAssertNotEqual(workerError["code"] as? String, "method_not_found")
        XCTAssertEqual(workerError["code"] as? String, "not_found")
    }

    @Test func testWorkspaceWorkerMethodRejectsWindowAliasInsteadOfDefaultWindowFallback() async throws {
        let socketPath = makeSocketPath("alias-worker")
        let tabManager = TabManager()
        TerminalController.shared.start(
            tabManager: tabManager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let params: [String: Any] = ["window": "window:2"]
        let requestLine = try makeV2RequestLine(
            method: "workspace.remote.pty_sessions",
            params: params
        )

        let mainEnvelope = try decodeV2Envelope(TerminalController.shared.handleSocketLine(requestLine))
        let mainError = try XCTUnwrap(mainEnvelope["error"] as? [String: Any])
        XCTAssertEqual(mainError["code"] as? String, "invalid_dispatch")

        let workerEnvelope = try await sendV2RequestAsync(
            method: "workspace.remote.pty_sessions",
            params: params,
            to: socketPath
        )
        try assertUnsupportedWorkspaceWindowAlias(workerEnvelope)
    }

    @Test func testHeartbeatMethodsSupportInProcessAndSocketDispatch() async throws {
        let socketPath = makeSocketPath("heartbeat-worker")
        let tabManager = TabManager()
        TerminalController.shared.start(
            tabManager: tabManager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        for method in ["system.ping", "system.capabilities"] {
            let requestLine = try makeV2RequestLine(method: method, params: [:])
            let mainEnvelope = try decodeV2Envelope(TerminalController.shared.handleSocketLine(requestLine))
            XCTAssertEqual(mainEnvelope["ok"] as? Bool, true, method)
            try assertHeartbeatResult(method: method, envelope: mainEnvelope)

            let workerEnvelope = try await sendV2RequestAsync(method: method, params: [:], to: socketPath)
            XCTAssertEqual(workerEnvelope["ok"] as? Bool, true, method)
            try assertHeartbeatResult(method: method, envelope: workerEnvelope)
        }
    }

    @Test func testMobilePanelArtifactMethodsRunOnSocketWorker() async throws {
        let socketPath = makeSocketPath("panel-artifact-worker")
        let tabManager = TabManager()
        TerminalController.shared.start(
            tabManager: tabManager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        for method in [
            "mobile.panel.artifact.stat",
            "mobile.panel.artifact.thumbnail",
        ] {
            let requestLine = try makeV2RequestLine(method: method, params: [:])
            let mainEnvelope = try decodeV2Envelope(TerminalController.shared.handleSocketLine(requestLine))
            let mainError = try XCTUnwrap(mainEnvelope["error"] as? [String: Any], method)
            XCTAssertEqual(mainError["code"] as? String, "invalid_dispatch", method)

            let workerEnvelope = try await sendV2RequestAsync(
                method: method,
                params: [:],
                to: socketPath
            )
            let workerError = try XCTUnwrap(workerEnvelope["error"] as? [String: Any], method)
            XCTAssertNotEqual(workerError["code"] as? String, "invalid_dispatch", method)
            XCTAssertNotEqual(workerError["code"] as? String, "method_not_found", method)
            XCTAssertNotEqual(workerError["code"] as? String, "internal_error", method)
            XCTAssertEqual(workerError["code"] as? String, "invalid_params", method)
        }

        // Fetch requires the authenticated mobile RPC execution context; a
        // local control socket must not bypass artifact-transfer authorization.
        let fetchEnvelope = try await sendV2RequestAsync(
            method: "mobile.panel.artifact.fetch",
            params: [:],
            to: socketPath
        )
        let fetchError = try XCTUnwrap(fetchEnvelope["error"] as? [String: Any])
        XCTAssertEqual(fetchError["code"] as? String, "method_not_found")
    }

    @Test func testV1PingRunsOnWorkerLaneAndStaysMainThreadCallable() async throws {
        let socketPath = makeSocketPath("v1-ping")
        let tabManager = TabManager()
        TerminalController.shared.start(
            tabManager: tabManager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        // v1 `ping` sits on the worker lane
        // (`ControlCommandExecutionPolicy(forV1Command:)`) but is
        // mainThreadCallable, so in-process main-thread dispatch must answer
        // inline instead of tripping the v1 invalid-dispatch guard.
        XCTAssertEqual(TerminalController.shared.handleSocketLine("ping"), "PONG")
        XCTAssertEqual(TerminalController.shared.handleSocketLine("PING"), "PONG")

        // Worker-lane proof: this synchronous round-trip blocks the main
        // thread in read() until the reply lands, so the reply can only
        // arrive if the connection thread serves `ping` without a
        // DispatchQueue.main.sync hop. A main-lane `ping` would deadlock here
        // (main waits on the reply, the reply waits on main).
        let responses = try sendCommands(["ping"], to: socketPath)
        XCTAssertEqual(responses, ["PONG"])

        // A main-lane v1 command still round-trips through the main hop. It
        // must be sent off-main (async, like sendV2RequestAsync) so the main
        // thread stays free to serve the command's DispatchQueue.main.sync.
        let mainLane = try await sendV1CommandsAsync(["current_workspace"], to: socketPath)
        XCTAssertEqual(mainLane.count, 1)
        XCTAssertFalse(mainLane[0].isEmpty)
    }

    @Test func testSurfaceReadTextIsServicedOnTheWorkerLane() async throws {
        let socketPath = makeSocketPath("v2-read-text-worker")
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true)
        defer {
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }
        // Release the focused terminal's Ghostty surface, as for a terminal
        // that was never shown. The read must start it and answer with its
        // text (#1472). A worker-lane dispatch drift (policy lists the method
        // but the worker switch case is missing) would instead answer the
        // loud "has no worker handler" backstop, and a coordinator re-lift
        // would answer method_not_found; both are caught here.
        let panel = try XCTUnwrap(workspace.focusedTerminalPanel)
        panel.surface.releaseHostedSurfaceForTesting()

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        // surface.read_text is worker-lane and NOT mainThreadCallable: an
        // in-process main-thread caller is rejected with invalid_dispatch
        // instead of running the (possibly multi-MB) scrollback formatting
        // inline on the main thread. A `read_text`'s reply cannot land while
        // the main thread is wedged (its Ghostty capture legitimately takes
        // one v2MainSync hop), so unlike the set_status worker-lane proof
        // below this round-trip runs with the main actor free.
        let inline = TerminalController.shared.handleSocketLine(
            #"{"id":"rt-main","method":"surface.read_text","params":{}}"#
        )
        XCTAssertTrue(inline.contains("invalid_dispatch"), inline)
        XCTAssertTrue(inline.contains("surface.read_text must run off the main thread"), inline)

        // Worker-lane round-trip from a background sender (timeout-bounded by
        // the await): the released surface is started and read.
        let envelope = try await sendV2RequestAsync(
            method: "surface.read_text",
            params: ["workspace_id": workspace.id.uuidString],
            to: socketPath
        )
        XCTAssertEqual(envelope["ok"] as? Bool, true, "\(envelope)")
        let result = try XCTUnwrap(envelope["result"] as? [String: Any], "\(envelope)")
        _ = try XCTUnwrap(result["text"] as? String, "\(envelope)")

        // v1 twin: read_screen shares the capture-hop/format-off-main split
        // and the not-mainThreadCallable policy.
        let v1Inline = TerminalController.shared.handleSocketLine("read_screen")
        XCTAssertEqual(v1Inline, "ERROR: read_screen must run off the main thread")
        panel.surface.releaseHostedSurfaceForTesting()
        let v1Replies = try await sendV1CommandsAsync(["read_screen"], to: socketPath)
        XCTAssertEqual(v1Replies.count, 1)
        XCTAssertFalse(v1Replies.first?.hasPrefix("ERROR") ?? true, "\(v1Replies)")
    }

    @Test func testSurfaceReadSelectionIsDiscoverableAndServicedOnTheWorkerLane() async throws {
        let socketPath = makeSocketPath("v2-read-selection-worker")
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true)
        defer {
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }
        let panel = try XCTUnwrap(workspace.focusedTerminalPanel)
        panel.surface.releaseHostedSurfaceForTesting()

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let capabilitiesEnvelope = try await sendV2RequestAsync(
            method: "system.capabilities",
            params: [:],
            to: socketPath
        )
        let capabilities = try XCTUnwrap(capabilitiesEnvelope["result"] as? [String: Any])
        let methods = try XCTUnwrap(capabilities["methods"] as? [String])
        XCTAssertTrue(methods.contains("surface.read_selection"))

        let inline = TerminalController.shared.handleSocketLine(
            #"{"id":"rs-main","method":"surface.read_selection","params":{}}"#
        )
        XCTAssertTrue(inline.contains("invalid_dispatch"), inline)
        XCTAssertTrue(inline.contains("surface.read_selection must run off the main thread"), inline)

        let envelope = try await sendV2RequestAsync(
            method: "surface.read_selection",
            params: ["workspace_id": workspace.id.uuidString],
            to: socketPath
        )
        XCTAssertEqual(envelope["ok"] as? Bool, false)
        let error = try XCTUnwrap(envelope["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "unavailable")
        XCTAssertEqual(error["message"] as? String, "Selection reading is currently unavailable.")
    }

    @Test func testSurfaceReadSelectionRoutesAnyPanelAndReturnsTheCommonShape() async throws {
        let socketPath = makeSocketPath("v2-read-selection-shape")
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true)
        let panel = SocketSurfaceSelectionPanel(selection: .selected(
            kind: .filePreview,
            text: "let answer = 42",
            filePath: "/tmp/Answer.swift",
            lineRange: SurfaceSelectionLineRange(start: 7, end: 7)
        ))
        workspace.panels[panel.id] = panel
        defer {
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let envelope = try await sendV2RequestAsync(
            method: "surface.read_selection",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface_id": panel.id.uuidString,
            ],
            to: socketPath
        )
        XCTAssertEqual(envelope["ok"] as? Bool, true)
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        XCTAssertEqual(result["has_selection"] as? Bool, true)
        XCTAssertEqual(result["kind"] as? String, "filepreview")
        XCTAssertEqual(result["text"] as? String, "let answer = 42")
        XCTAssertEqual(result["file_path"] as? String, "/tmp/Answer.swift")
        XCTAssertEqual(result["workspace_id"] as? String, workspace.id.uuidString)
        XCTAssertEqual(result["surface_id"] as? String, panel.id.uuidString)
        let lineRange = try XCTUnwrap(result["line_range"] as? [String: Any])
        XCTAssertEqual((lineRange["start"] as? NSNumber)?.intValue, 7)
        XCTAssertEqual((lineRange["end"] as? NSNumber)?.intValue, 7)
        let encoded = try XCTUnwrap(result["base64"] as? String)
        let decoded = try XCTUnwrap(Data(base64Encoded: encoded))
        XCTAssertEqual(String(decoding: decoded, as: UTF8.self), "let answer = 42")
    }

    @Test func testSurfaceReadSelectionFailsClosedForExplicitSelectors() async throws {
        let socketPath = makeSocketPath("v2-read-selection-invalid-selector")
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true)
        defer {
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        for selector in [
            "window_id",
            "group_id",
            "workspace_id",
            "surface_id",
            "terminal_id",
            "tab_id",
            "pane_id",
        ] {
            let malformedEnvelope = try await sendV2RequestAsync(
                method: "surface.read_selection",
                params: [selector: "not-a-selector"],
                to: socketPath
            )
            XCTAssertEqual(malformedEnvelope["ok"] as? Bool, false, selector)
            let malformedError = try XCTUnwrap(
                malformedEnvelope["error"] as? [String: Any],
                selector
            )
            XCTAssertEqual(
                malformedError["code"] as? String,
                "invalid_params",
                selector
            )
            XCTAssertEqual(
                malformedError["message"] as? String,
                "Invalid selector for `\(selector)`.",
                selector
            )
            let malformedData = try XCTUnwrap(
                malformedError["data"] as? [String: Any],
                selector
            )
            XCTAssertEqual(malformedData["selector"] as? String, selector)
        }

        let missingEnvelope = try await sendV2RequestAsync(
            method: "surface.read_selection",
            params: [
                "workspace_id": workspace.id.uuidString,
                "pane_id": UUID().uuidString,
            ],
            to: socketPath
        )
        XCTAssertEqual(missingEnvelope["ok"] as? Bool, false)
        let missingError = try XCTUnwrap(missingEnvelope["error"] as? [String: Any])
        XCTAssertEqual(missingError["code"] as? String, "not_found")
        XCTAssertEqual(missingError["message"] as? String, "No surface is focused.")
    }

    @Test func testV1SetStatusIsServicedOnWorkerLaneWhileMainThreadIsBlocked() throws {
        let socketPath = makeSocketPath("v1-status-worker")
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true)
        defer {
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        // Worker-lane proof for a migrated telemetry verb (tranche B1): the
        // scoped set_status path is parse + TerminalMutationBus enqueue with
        // zero v2MainSync hops, so its reply must arrive while this test
        // wedges the main thread in the semaphore wait below. The verb is
        // mainThreadCallable, so the round-trip has to be sent from a
        // background queue — an in-process main-thread send would run inline
        // and prove nothing. A regression that reroutes the verb to the main
        // lane (or adds a main hop to the scoped path) turns this into a
        // bounded timeout failure, not a deadlock, because the sender thread
        // just parks in read() until then.
        let command = "set_status build ok --tab=\(workspace.id.uuidString)"
        let replyArrived = DispatchSemaphore(value: 0)
        let replyBox = WorkerLaneReplyBox()
        DispatchQueue.global(qos: .userInitiated).async {
            replyBox.store(Result { try self.sendV1Commands([command], to: socketPath) })
            replyArrived.signal()
        }

        let waited = replyArrived.wait(timeout: .now() + 5)
        XCTAssertEqual(
            waited == .success,
            true,
            "set_status must be serviced on the socket-worker lane; its reply did not arrive while the main thread was blocked"
        )
        XCTAssertEqual(try replyBox.take(), ["OK"])

        // The mutation is bus-deferred and the main thread has been held by
        // this test since before the send, so the reply necessarily preceded
        // the apply; drain and verify the deferred write lands.
        XCTAssertNil(workspace.statusEntries["build"])
        TerminalMutationBus.shared.drainForTesting()
        XCTAssertEqual(workspace.statusEntries["build"]?.value, "ok")
    }

    private func assertHeartbeatResult(method: String, envelope: [String: Any], file: StaticString = #filePath, line: UInt = #line) throws {
        let result = try XCTUnwrap(envelope["result"] as? [String: Any], method, file: file, line: line)
        switch method {
        case "system.ping":
            XCTAssertEqual(result["pong"] as? Bool, true, file: file, line: line)
        case "system.capabilities":
            let methods = try XCTUnwrap(result["methods"] as? [String], method, file: file, line: line)
            let advertisedMethods = Set(methods)
            let expectedMethods: Set<String> = [
                "system.ping",
                "system.capabilities",
                "mobile.host.status",
                "mobile.attach_ticket.create",
                "mobile.workspace.list",
                "workspace.list",
                "workspace.create",
                "mobile.terminal.create",
                "terminal.create",
                "mobile.terminal.input",
                "terminal.input",
                "mobile.terminal.replay",
                "terminal.replay",
                "mobile.terminal.viewport",
                "terminal.viewport",
                "mobile.panel.artifact.stat",
                // fetch is mobile-only (authenticated execution context); the
                // local socket neither serves nor advertises it.
                "mobile.panel.artifact.thumbnail",
                "mobile.events.subscribe",
                "mobile.events.unsubscribe",
                // Cloud VM methods used by the CLI must stay discoverable so
                // capability-aware agents do not reject valid operations.
                "vm.env_set",
                "vm.file_put",
                "vm.pause",
                "vm.hygiene",
                "vm.resume",
                "vm.restart",
                "vm.reflection",
                "vm.snapshot_list",
                "vm.snapshot_delete",
                "vm.terminal_output",
                "vm.terminal_wait_exit",
                "browser.profiles.list",
                "browser.profiles.create",
                "browser.profiles.rename",
                "browser.profiles.clear",
                "browser.profiles.delete",
                "browser.import.cookies",
                "browser.import.dialog",
                "workspace.move",
                "workspace.status.get",
                "workspace.status.set",
                "workspace.status.cycle",
                "workspace.todo.list",
                "workspace.todo.add",
                "workspace.todo.edit",
                "workspace.todo.remove",
                "workspace.todo.move",
                "workspace.todo.open",
                "workspace.todo.set",
                "workspace.todo.set_state",
                "workspace.todo.clear",
                "notification.feed.list",
                "notification.feed.mark_read",
                "notification.feed.mark_unread",
                "notification.feed.mark_all_read",
                "surface.ssh_session_attach.resolve",
            ]
            XCTAssertTrue(
                expectedMethods.isSubset(of: advertisedMethods),
                "Missing capabilities: \(expectedMethods.subtracting(advertisedMethods).sorted())",
                file: file,
                line: line
            )
        default:
            XCTFail("Unexpected heartbeat method \(method)", file: file, line: line)
        }
    }

    @Test func testRemotePTYBridgeWaitForReadyRunsOnSocketWorker() async throws {
        let socketPath = makeSocketPath("pty-bridge-worker")
        let tabManager = TabManager()
        TerminalController.shared.start(
            tabManager: tabManager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let params: [String: Any] = [
            "workspace_id": UUID().uuidString,
            "session_id": "session",
            "attachment_id": "attachment",
            "wait_for_ready": true,
        ]
        let requestLine = try makeV2RequestLine(
            method: "workspace.remote.pty_bridge",
            params: params
        )

        let mainEnvelope = try decodeV2Envelope(TerminalController.shared.handleSocketLine(requestLine))
        let mainError = try XCTUnwrap(mainEnvelope["error"] as? [String: Any])
        XCTAssertEqual(mainError["code"] as? String, "invalid_dispatch")

        let workerEnvelope = try await sendV2RequestAsync(
            method: "workspace.remote.pty_bridge",
            params: params,
            to: socketPath
        )
        let workerError = try XCTUnwrap(workerEnvelope["error"] as? [String: Any])
        XCTAssertNotEqual(workerError["code"] as? String, "invalid_dispatch")
        XCTAssertNotEqual(workerError["code"] as? String, "method_not_found")
        XCTAssertEqual(workerError["code"] as? String, "not_found")
    }

    @Test func testRemotePTYAttachEndRoutesMovedSurfaceToCurrentWorkspace() throws {
        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        defer { AppDelegate.shared = previousAppDelegate }

        let manager = TabManager()
        let moved = try makeMovedRemotePTYSurface(in: manager)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowId)
        }

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: makeSocketPath("pty-end"),
            accessMode: .allowAll
        )

        let requestLine = try makeV2RequestLine(
            method: "workspace.remote.pty_attach_end",
            params: [
                "workspace_id": moved.source.id.uuidString,
                "surface_id": moved.panel.id.uuidString,
                "session_id": moved.sessionID,
            ]
        )
        let envelope = try decodeV2Envelope(TerminalController.shared.handleSocketLine(requestLine))

        XCTAssertEqual(envelope["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(envelope)")
        let result = try XCTUnwrap(envelope["result"] as? [String: Any])
        XCTAssertEqual(result["window_id"] as? String, windowId.uuidString)
        XCTAssertEqual(result["workspace_id"] as? String, moved.destination.id.uuidString)
        XCTAssertEqual(result["surface_id"] as? String, moved.panel.id.uuidString)
        XCTAssertEqual(result["cleared_remote_pty_session"] as? Bool, true)
        XCTAssertEqual(result["untracked_remote_terminal"] as? Bool, true)
        XCTAssertFalse(moved.destination.isRemoteTerminalSurface(moved.panel.id))
        XCTAssertEqual(moved.destination.activeRemoteTerminalSessionCount, 0)
    }

    @Test func testWindowDockRemoteReadinessSurvivesLaunchWorkspaceRemoval() throws {
        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = previousAppDelegate }

        let manager = TabManager()
        let sourceWorkspace = try #require(manager.selectedWorkspace)
        _ = manager.addWorkspace(select: false, eagerLoadTerminal: false)
        let windowID = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowID)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowID)
        }

        let configuration = WorkspaceRemoteConfiguration(
            destination: "cmux-macmini",
            port: nil,
            identityFile: nil,
            sshOptions: [],
            localProxyPort: nil,
            relayPort: 64_011,
            relayID: String(repeating: "a", count: 16),
            relayToken: String(repeating: "b", count: 64),
            localSocketPath: "/tmp/cmux-debug-test.sock",
            terminalStartupCommand: "ssh cmux-macmini"
        )
        sourceWorkspace.configureRemoteConnection(configuration, autoConnect: false)
        let surfaceID = try #require(sourceWorkspace.focusedTerminalPanel?.id)
        let terminalLifecycleID = try #require(
            sourceWorkspace.focusedTerminalPanel?.surface.startupEnvironmentValue(
                "CMUX_TERMINAL_LIFECYCLE_ID"
            ).flatMap(UUID.init(uuidString:))
        )
        let windowDock = appDelegate.windowDock(forWindowId: windowID)
        let dockPaneID = try #require(windowDock.bonsplitController.allPaneIds.first)
        let ownedConfiguration = try #require(sourceWorkspace.remoteConfiguration)
        let transfer = try #require(sourceWorkspace.detachSurface(panelId: surfaceID))
        #expect(transfer.remoteCleanupConfiguration == ownedConfiguration)
        #expect(
            windowDock.attachDetachedSurface(transfer, inPane: dockPaneID, focus: false)
                == surfaceID
        )

        manager.closeWorkspace(sourceWorkspace)
        #expect(!manager.tabs.contains(where: { $0.id == sourceWorkspace.id }))

        let attemptID = UUID()
        guard case .resolved = TerminalController.shared
            .controlWorkspaceRemoteTerminalSessionLaunching(
                workspaceID: sourceWorkspace.id,
                surfaceID: surfaceID,
                terminalLifecycleID: terminalLifecycleID,
                attemptID: attemptID
            ) else {
            Issue.record("window Dock lost launch-attempt ownership with its launch workspace")
            return
        }

        #expect(TerminalController.shared.controlWorkspaceRemoteTerminalSessionConnected(
            workspaceID: sourceWorkspace.id,
            surfaceID: surfaceID,
            authority: .relayPort(
                64_012,
                terminalLifecycleID: terminalLifecycleID
            ),
            attemptID: attemptID
        ) == .notFound)

        guard case .resolved(
            let resolvedWindowID,
            let resolvedWorkspaceID,
            let remoteStatus
        ) = TerminalController.shared.controlWorkspaceRemoteTerminalSessionConnected(
            workspaceID: sourceWorkspace.id,
            surfaceID: surfaceID,
            authority: .relayPort(
                64_011,
                terminalLifecycleID: terminalLifecycleID
            ),
            attemptID: attemptID
        ) else {
            Issue.record("window Dock lost readiness ownership with its launch workspace")
            return
        }
        #expect(resolvedWindowID == windowID)
        #expect(resolvedWorkspaceID == nil)
        #expect(remoteStatus == .object([:]))
    }

    @Test func testRelayReadinessRejectsAnotherTerminalProcessGeneration() async throws {
        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        AppDelegate.shared = appDelegate
        defer { AppDelegate.shared = previousAppDelegate }

        let manager = TabManager()
        let workspace = try #require(manager.selectedWorkspace)
        let windowID = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowID)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowID)
        }
        let socketPath = makeSocketPath("relay-generation")
        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let configuration = WorkspaceRemoteConfiguration(
            destination: "cmux-macmini",
            port: nil,
            identityFile: nil,
            sshOptions: [],
            localProxyPort: nil,
            relayPort: 64_011,
            relayID: String(repeating: "a", count: 16),
            relayToken: String(repeating: "b", count: 64),
            localSocketPath: socketPath,
            terminalStartupCommand: "ssh cmux-macmini"
        )
        workspace.configureRemoteConnection(configuration, autoConnect: false)
        let surfaceID = try #require(workspace.focusedTerminalPanel?.id)

        let response = try await sendV2RequestAsync(
            method: "workspace.remote.terminal_session_connected",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface_id": surfaceID.uuidString,
                "relay_port": 64_011,
                "terminal_lifecycle_id": UUID().uuidString,
                "attempt_id": UUID().uuidString,
            ],
            to: socketPath
        )

        #expect(response["ok"] as? Bool == false)
        let error = try #require(response["error"] as? [String: Any])
        #expect(error["code"] as? String == "not_found")
        #expect(
            workspace.remoteTerminalSessionStatesBySurfaceId[surfaceID]?.phase
                == .launching
        )
    }

    @Test func testRemotePTYRejectsWorkspaceSurfaceMismatchWithoutMovedSurfaceOptIn() async throws {
        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        defer { AppDelegate.shared = previousAppDelegate }

        let socketPath = makeSocketPath("pty-mismatch")
        let manager = TabManager()
        let moved = try makeMovedRemotePTYSurface(in: manager)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowId)
        }

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let response = try await sendV2RequestAsync(
            method: "workspace.remote.pty_resize",
            params: [
                "workspace_id": moved.source.id.uuidString,
                "surface_id": moved.panel.id.uuidString,
                "session_id": moved.sessionID,
                "attachment_id": moved.panel.id.uuidString,
                "attachment_token": "token",
                "cols": 100,
                "rows": 30,
            ],
            to: socketPath
        )

        XCTAssertEqual(response["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(response)")
        let error = try XCTUnwrap(response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "invalid_params")
        XCTAssertEqual(error["message"] as? String, "surface_id does not belong to workspace_id")
        let data = try XCTUnwrap(error["data"] as? [String: Any])
        XCTAssertEqual(data["workspace_id"] as? String, moved.source.id.uuidString)
        XCTAssertEqual(data["surface_id"] as? String, moved.panel.id.uuidString)
        XCTAssertEqual(data["resolved_workspace_id"] as? String, moved.destination.id.uuidString)
    }

    @Test func testRemotePTYResizeRoutesMovedSurfaceToCurrentWorkspace() async throws {
        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        defer { AppDelegate.shared = previousAppDelegate }

        let socketPath = makeSocketPath("pty-move")
        let manager = TabManager()
        let moved = try makeMovedRemotePTYSurface(in: manager)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowId)
        }

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let response = try await sendV2RequestAsync(
            method: "workspace.remote.pty_resize",
            params: [
                "workspace_id": moved.source.id.uuidString,
                "surface_id": moved.panel.id.uuidString,
                "session_id": moved.sessionID,
                "attachment_id": moved.panel.id.uuidString,
                "attachment_token": "token",
                "cols": 100,
                "rows": 30,
                "allow_moved_surface": true,
            ],
            to: socketPath
        )

        XCTAssertEqual(response["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(response)")
        let error = try XCTUnwrap(response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "remote_pty_error")
        let data = try XCTUnwrap(error["data"] as? [String: Any])
        let locatedWorkspaceId = appDelegate.workspaceContainingPanel(
            panelId: moved.panel.id,
            preferredWorkspaceId: moved.source.id
        )?.workspace.id.uuidString
        XCTAssertEqual(
            data["workspace_id"] as? String,
            moved.destination.id.uuidString,
            "source=\(moved.source.id.uuidString) destination=\(moved.destination.id.uuidString) " +
            "located=\(locatedWorkspaceId ?? "nil") " +
            "sourceActive=\(moved.source.surfaceIdFromPanelId(moved.panel.id) != nil) " +
            "destinationActive=\(moved.destination.surfaceIdFromPanelId(moved.panel.id) != nil)"
        )
        XCTAssertEqual(data["session_id"] as? String, moved.sessionID)
        XCTAssertEqual(data["attachment_id"] as? String, moved.panel.id.uuidString)
    }

    @Test func testRemotePTYBridgeRoutesMovedSurfaceToCurrentWorkspace() async throws {
        let previousAppDelegate = AppDelegate.shared
        let appDelegate = AppDelegate()
        defer { AppDelegate.shared = previousAppDelegate }

        let socketPath = makeSocketPath("pty-bridge-move")
        let manager = TabManager()
        let moved = try makeMovedRemotePTYSurface(in: manager)
        let windowId = appDelegate.registerMainWindowContextForTesting(tabManager: manager)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: windowId)
            appDelegate.forgetRecoverableMainWindowRoute(windowId: windowId)
        }

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let response = try await sendV2RequestAsync(
            method: "workspace.remote.pty_bridge",
            params: [
                "workspace_id": moved.source.id.uuidString,
                "surface_id": moved.panel.id.uuidString,
                "session_id": moved.sessionID,
                "attachment_id": moved.panel.id.uuidString,
                "command": "",
                "require_existing": true,
                "allow_moved_surface": true,
            ],
            to: socketPath
        )

        XCTAssertEqual(response["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(response)")
        let error = try XCTUnwrap(response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "remote_pty_error")
        let data = try XCTUnwrap(error["data"] as? [String: Any])
        XCTAssertEqual(data["workspace_id"] as? String, moved.destination.id.uuidString)
        XCTAssertEqual(data["session_id"] as? String, moved.sessionID)
        XCTAssertEqual(data["attachment_id"] as? String, moved.panel.id.uuidString)
    }

    @Test func testRemotePTYAllWorkspacesTreatsMissingPTYListAsUnsupported() {
        let unsupported = NSError(
            domain: "cmux.remote.daemon.rpc",
            code: 14,
            userInfo: [
                NSLocalizedDescriptionKey: "pty.list failed (method_not_found): Unknown method",
            ]
        )
        XCTAssertTrue(remotePTYSessionListErrorIsUnsupportedDaemon(unsupported))

        let notReady = NSError(
            domain: "cmux.remote.pty",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: "remote daemon is not ready",
            ]
        )
        XCTAssertFalse(remotePTYSessionListErrorIsUnsupportedDaemon(notReady))

        let differentRPCMethod = NSError(
            domain: "cmux.remote.daemon.rpc",
            code: 14,
            userInfo: [
                NSLocalizedDescriptionKey: "pty.close failed (method_not_found): Unknown method",
            ]
        )
        XCTAssertFalse(remotePTYSessionListErrorIsUnsupportedDaemon(differentRPCMethod))
    }

    @Test func testNotificationCreateUsesExplicitSurfaceIDWhenProvided() async throws {
        let socketPath = makeSocketPath("notify-surface")
        let store = TerminalNotificationStore.shared
        let appDelegate = AppDelegate.shared ?? AppDelegate()
        let manager = appDelegate.tabManager ?? TabManager()

        let originalTabManager = appDelegate.tabManager
        let originalNotificationStore = appDelegate.notificationStore

        store.replaceNotificationsForTesting([])
        store.configureNotificationDeliveryHandlerForTesting { _, _ in }
        appDelegate.tabManager = manager
        appDelegate.notificationStore = store

        let workspace = manager.addWorkspace(select: true)
        defer {
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
            store.replaceNotificationsForTesting([])
            store.resetNotificationDeliveryHandlerForTesting()
            appDelegate.tabManager = originalTabManager
            appDelegate.notificationStore = originalNotificationStore
        }

        guard let focusedPanelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with a focused panel")
            return
        }
        guard let targetPanel = workspace.newTerminalSplit(from: focusedPanelId, orientation: .horizontal) else {
            XCTFail("Expected split panel to be created")
            return
        }
        workspace.focusPanel(focusedPanelId)

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let response = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let response = try self.sendV2Request(
                        method: "notification.create",
                        params: [
                            "workspace_id": workspace.id.uuidString,
                            "surface_id": targetPanel.id.uuidString,
                            "title": "Targeted"
                        ],
                        to: socketPath
                    )
                    continuation.resume(returning: response)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        XCTAssertEqual(response["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(response)")
        let result = try XCTUnwrap(response["result"] as? [String: Any], "Unexpected JSON-RPC response: \(response)")
        XCTAssertEqual(result["surface_id"] as? String, targetPanel.id.uuidString)
        XCTAssertTrue(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: targetPanel.id))
        XCTAssertFalse(store.hasUnreadNotification(forTabId: workspace.id, surfaceId: focusedPanelId))
    }

    @Test func testPaneCreateStartupEnvironmentMarksManagedSubagentForRawNotificationSuppression() async throws {
        let socketPath = makeSocketPath("pane-env")
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true)
        let defaults = UserDefaults.standard
        let previousSuppressionDefault = defaults.object(forKey: IntegrationsCatalogSection().suppressSubagentNotifications.userDefaultsKey)

        defaults.set(true, forKey: IntegrationsCatalogSection().suppressSubagentNotifications.userDefaultsKey)
        defer {
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
            if let previousSuppressionDefault {
                defaults.set(previousSuppressionDefault, forKey: IntegrationsCatalogSection().suppressSubagentNotifications.userDefaultsKey)
            } else {
                defaults.removeObject(forKey: IntegrationsCatalogSection().suppressSubagentNotifications.userDefaultsKey)
            }
        }

        let sourcePanelId = try XCTUnwrap(workspace.focusedPanelId)
        XCTAssertFalse(workspace.suppressesRawTerminalNotification(panelId: sourcePanelId))

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let response = try await sendV2RequestAsync(
            method: "pane.create",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface_id": sourcePanelId.uuidString,
                "direction": "right",
                "startup_environment": [
                    "CMUX_AGENT_MANAGED_SUBAGENT": "1"
                ]
            ],
            to: socketPath
        )

        XCTAssertEqual(response["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(response)")
        let result = try XCTUnwrap(response["result"] as? [String: Any], "Unexpected JSON-RPC response: \(response)")
        let newSurfaceIDString = try XCTUnwrap(result["surface_id"] as? String)
        let newSurfaceID = try XCTUnwrap(UUID(uuidString: newSurfaceIDString))
        let newPanel = try XCTUnwrap(workspace.panels[newSurfaceID] as? TerminalPanel)

        XCTAssertEqual(newPanel.surface.startupEnvironmentValue("CMUX_AGENT_MANAGED_SUBAGENT"), "1")
        XCTAssertTrue(workspace.suppressesRawTerminalNotification(panelId: newSurfaceID))
        XCTAssertFalse(workspace.suppressesRawTerminalNotification(panelId: sourcePanelId))
    }

    @Test func testSurfaceRelayRPCsReturnResolvedFocusedSurfaceWhenSurfaceIDOmitted() async throws {
        let socketPath = makeSocketPath("relay-fallback")
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true)

        defer {
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        guard let focusedPanelId = workspace.focusedPanelId else {
            XCTFail("Expected selected workspace with a focused panel")
            return
        }

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let reportTTYResponse = try await sendV2RequestAsync(
            method: "surface.report_tty",
            params: [
                "workspace_id": workspace.id.uuidString,
                "tty_name": "ttys999"
            ],
            to: socketPath
        )

        XCTAssertEqual(reportTTYResponse["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(reportTTYResponse)")
        let reportTTYResult = try XCTUnwrap(reportTTYResponse["result"] as? [String: Any], "Unexpected JSON-RPC response: \(reportTTYResponse)")
        XCTAssertEqual(reportTTYResult["surface_id"] as? String, focusedPanelId.uuidString)
        XCTAssertEqual(workspace.surfaceTTYNames[focusedPanelId], "ttys999")

        let portsKickResponse = try await sendV2RequestAsync(
            method: "surface.ports_kick",
            params: ["workspace_id": workspace.id.uuidString],
            to: socketPath
        )

        XCTAssertEqual(portsKickResponse["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(portsKickResponse)")
        let portsKickResult = try XCTUnwrap(portsKickResponse["result"] as? [String: Any], "Unexpected JSON-RPC response: \(portsKickResponse)")
        XCTAssertEqual(portsKickResult["surface_id"] as? String, focusedPanelId.uuidString)
    }

    @Test func testSurfaceRelayRPCsRejectExplicitUnknownSurfaceID() async throws {
        let socketPath = makeSocketPath("relay-invalid")
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: true)

        defer {
            if manager.tabs.contains(where: { $0.id == workspace.id }) {
                manager.closeWorkspace(workspace)
            }
        }

        let unknownSurfaceId = UUID()

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let reportTTYResponse = try await sendV2RequestAsync(
            method: "surface.report_tty",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface_id": unknownSurfaceId.uuidString,
                "tty_name": "ttys999"
            ],
            to: socketPath
        )

        XCTAssertEqual(reportTTYResponse["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(reportTTYResponse)")
        let reportTTYError = try XCTUnwrap(reportTTYResponse["error"] as? [String: Any], "Unexpected JSON-RPC response: \(reportTTYResponse)")
        XCTAssertEqual(reportTTYError["code"] as? String, "not_found")
        let reportTTYData = try XCTUnwrap(reportTTYError["data"] as? [String: Any], "Expected error data payload")
        XCTAssertEqual(reportTTYData["surface_id"] as? String, unknownSurfaceId.uuidString)
        XCTAssertTrue(workspace.surfaceTTYNames.isEmpty)

        let portsKickResponse = try await sendV2RequestAsync(
            method: "surface.ports_kick",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface_id": unknownSurfaceId.uuidString
            ],
            to: socketPath
        )

        XCTAssertEqual(portsKickResponse["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(portsKickResponse)")
        let portsKickError = try XCTUnwrap(portsKickResponse["error"] as? [String: Any], "Unexpected JSON-RPC response: \(portsKickResponse)")
        XCTAssertEqual(portsKickError["code"] as? String, "not_found")
        let portsKickData = try XCTUnwrap(portsKickError["data"] as? [String: Any], "Expected error data payload")
        XCTAssertEqual(portsKickData["surface_id"] as? String, unknownSurfaceId.uuidString)
    }

    @Test func testWorkspaceCloseRejectsPinnedWorkspace() async throws {
        let socketPath = makeSocketPath("close-pinned")
        let manager = TabManager()
        let pinnedWorkspace = manager.addWorkspace(select: false)
        manager.setPinned(pinnedWorkspace, pinned: true)

        TerminalController.shared.start(
            tabManager: manager,
            socketPath: socketPath,
            accessMode: .allowAll
        )
        try waitForSocket(at: socketPath)

        let response = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let response = try self.sendV2Request(
                        method: "workspace.close",
                        params: ["workspace_id": pinnedWorkspace.id.uuidString],
                        to: socketPath
                    )
                    continuation.resume(returning: response)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        XCTAssertEqual(response["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(response)")
        let error = try XCTUnwrap(response["error"] as? [String: Any], "Unexpected JSON-RPC response: \(response)")
        XCTAssertEqual(error["code"] as? String, "protected")

        let data = try XCTUnwrap(error["data"] as? [String: Any], "Expected error data payload")
        XCTAssertEqual(data["workspace_id"] as? String, pinnedWorkspace.id.uuidString)
        XCTAssertEqual(data["pinned"] as? Bool, true)
        XCTAssertTrue(manager.tabs.contains(where: { $0.id == pinnedWorkspace.id }))
    }

    @Test func testV2SurfaceCloseCommandsRecordRecentlyClosedHistory() throws {
        ClosedItemHistoryStore.shared.removeAll()
        let defaults = UserDefaults.standard
        let previousBrowserDisabled = defaults.object(forKey: BrowserAvailabilitySettings.disabledKey)
        BrowserAvailabilitySettings.setDisabled(true)
        defer {
            ClosedItemHistoryStore.shared.removeAll()
            if let previousBrowserDisabled {
                defaults.set(previousBrowserDisabled, forKey: BrowserAvailabilitySettings.disabledKey)
            } else {
                defaults.removeObject(forKey: BrowserAvailabilitySettings.disabledKey)
            }
            TerminalController.shared.setActiveTabManager(nil)
        }

        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let pane = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        let terminalPanel = try XCTUnwrap(workspace.newTerminalSurface(inPane: pane, focus: true))
        workspace.setPanelCustomTitle(panelId: terminalPanel.id, title: "Socket Terminal")
        let browserPanel = try XCTUnwrap(workspace.newBrowserSurface(
            inPane: pane,
            focus: true,
            creationPolicy: .restoration
        ))
        workspace.setPanelCustomTitle(panelId: browserPanel.id, title: "Socket Browser")
        TerminalController.shared.setActiveTabManager(manager)

        let terminalClose = try handleV2Request(
            method: "surface.close",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface_id": terminalPanel.id.uuidString
            ]
        )
        XCTAssertEqual(terminalClose["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(terminalClose)")
        XCTAssertNil(workspace.panels[terminalPanel.id])

        let browserClose = try handleV2Request(
            method: "browser.tab.close",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface_id": browserPanel.id.uuidString
            ]
        )
        XCTAssertEqual(browserClose["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(browserClose)")
        XCTAssertNil(workspace.panels[browserPanel.id])

        XCTAssertEqual(
            ClosedItemHistoryStore.shared.menuSnapshot().items.map(\.title),
            ["Socket Browser", "Socket Terminal"]
        )
    }

    @Test func testBrowserOpenSplitDoesNotExternallyOpenDiffViewerWhenBrowserDisabled() throws {
        let defaults = UserDefaults.standard
        let previousBrowserDisabled = defaults.object(forKey: BrowserAvailabilitySettings.disabledKey)
        BrowserAvailabilitySettings.setDisabled(true)
        defer {
            if let previousBrowserDisabled {
                defaults.set(previousBrowserDisabled, forKey: BrowserAvailabilitySettings.disabledKey)
            } else {
                defaults.removeObject(forKey: BrowserAvailabilitySettings.disabledKey)
            }
            TerminalController.shared.setActiveTabManager(nil)
        }

        TerminalController.shared.setActiveTabManager(TabManager())
        let token = UUID().uuidString.lowercased()
        let response = try handleV2Request(
            method: "browser.open_split",
            params: [
                "url": "\(CmuxDiffViewerURLSchemeHandler.scheme)://\(token)/diff.html",
                "diff_viewer_token": token
            ]
        )

        XCTAssertEqual(response["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(response)")
        let error = try XCTUnwrap(response["error"] as? [String: Any], "Unexpected JSON-RPC response: \(response)")
        XCTAssertEqual(error["code"] as? String, "browser_disabled")
    }

    @Test func browserZoomSetReportsRenderLimitDetailsForOversizedViewportCombination() throws {
        let manager = TabManager()
        defer {
            manager.tabs.forEach { $0.teardownAllPanels() }
            TerminalController.shared.setActiveTabManager(nil)
        }

        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let pane = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        let browserPanel = try XCTUnwrap(workspace.newBrowserSurface(
            inPane: pane,
            focus: true,
            creationPolicy: .restoration
        ))
        TerminalController.shared.setActiveTabManager(manager)

        let viewportResponse = try handleV2Request(
            method: "browser.viewport.set",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface_id": browserPanel.id.uuidString,
                "width": 4_096,
                "height": 4_096,
            ]
        )
        XCTAssertEqual(viewportResponse["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(viewportResponse)")
        XCTAssertTrue(browserPanel.setPageZoomFactor(1.4))

        let response = try handleV2Request(
            method: "browser.zoom.set",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface_id": browserPanel.id.uuidString,
                "direction": "in",
            ]
        )

        XCTAssertEqual(response["ok"] as? Bool, false, "Unexpected JSON-RPC response: \(response)")
        let error = try XCTUnwrap(response["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "invalid_params")
        let data = try XCTUnwrap(error["data"] as? [String: Any])
        XCTAssertEqual(data["reason"] as? String, "viewport_zoom_render_geometry_too_large")
        let requestedPageZoom = try XCTUnwrap(data["requested_page_zoom"] as? Double)
        let maximumPageZoom = try XCTUnwrap(data["maximum_page_zoom"] as? Double)
        #expect(abs(requestedPageZoom - 1.5) < 0.000_001)
        #expect(abs(maximumPageZoom - 2.0.squareRoot()) < 0.000_001)
        #expect(abs(browserPanel.currentPageZoomFactor() - 1.4) < 0.000_001)
    }

    @Test func browserZoomSetAcceptsNumericValueAndExplicitSurfaceAlias() throws {
        let manager = TabManager()
        let defaults = UserDefaults.standard
        let defaultZoomKey = "browserDefaultZoomLevel"
        // Snapshot the persisted value, not object(forKey:): the resolved value
        // includes the fallback registered by BrowserPanel's defaults bootstrap,
        // and the restore below would persist that fallback for a key that was
        // never actually written.
        let domainName = Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName
        let previousDefaultZoom = defaults.persistentDomain(forName: domainName)?[defaultZoomKey]
        defaults.set(0.8, forKey: defaultZoomKey)
        defer {
            manager.tabs.forEach { $0.teardownAllPanels() }
            if let previousDefaultZoom {
                defaults.set(previousDefaultZoom, forKey: defaultZoomKey)
            } else {
                defaults.removeObject(forKey: defaultZoomKey)
            }
            TerminalController.shared.setActiveTabManager(nil)
        }

        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let pane = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        let focusedBrowser = try XCTUnwrap(workspace.newBrowserSurface(
            inPane: pane,
            focus: true,
            creationPolicy: .restoration
        ))
        let targetBrowser = try XCTUnwrap(workspace.newBrowserSurface(
            inPane: pane,
            focus: false,
            creationPolicy: .restoration
        ))
        XCTAssertTrue(focusedBrowser.setPageZoomFactor(1.2))
        XCTAssertTrue(targetBrowser.setPageZoomFactor(1.4))
        TerminalController.shared.setActiveTabManager(manager)

        let response = try handleV2Request(
            method: "browser.zoom.set",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface": targetBrowser.id.uuidString,
                "zoom": 0.8,
            ]
        )

        XCTAssertEqual(response["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(response)")
        XCTAssertEqual(Double(targetBrowser.currentPageZoomFactor()), 0.8, accuracy: 0.000_001)
        XCTAssertEqual(Double(focusedBrowser.currentPageZoomFactor()), 1.2, accuracy: 0.000_001)

        let resetResponse = try handleV2Request(
            method: "browser.zoom.set",
            params: [
                "workspace_id": workspace.id.uuidString,
                "surface": targetBrowser.id.uuidString,
                "direction": "reset",
            ]
        )
        XCTAssertEqual(resetResponse["ok"] as? Bool, true, "Unexpected JSON-RPC response: \(resetResponse)")
        XCTAssertEqual(Double(targetBrowser.currentPageZoomFactor()), 0.8, accuracy: 0.000_001)
        XCTAssertEqual(Double(focusedBrowser.currentPageZoomFactor()), 1.2, accuracy: 0.000_001)
    }

    @Test func testLegacyCloseSurfaceCommandRecordsRecentlyClosedHistory() throws {
        ClosedItemHistoryStore.shared.removeAll()
        defer {
            ClosedItemHistoryStore.shared.removeAll()
            TerminalController.shared.setActiveTabManager(nil)
        }

        let manager = TabManager()
        let workspace = try XCTUnwrap(manager.selectedWorkspace)
        let pane = try XCTUnwrap(workspace.bonsplitController.allPaneIds.first)
        let panel = try XCTUnwrap(workspace.newTerminalSurface(inPane: pane, focus: true))
        workspace.setPanelCustomTitle(panelId: panel.id, title: "Legacy Socket Terminal")
        TerminalController.shared.setActiveTabManager(manager)

        let response = TerminalController.shared.handleSocketLine("close_surface \(panel.id.uuidString)")

        XCTAssertEqual(response, "OK")
        XCTAssertNil(workspace.panels[panel.id])
        XCTAssertEqual(
            ClosedItemHistoryStore.shared.menuSnapshot().items.map(\.title),
            ["Legacy Socket Terminal"]
        )
    }

    private func waitForSocket(at path: String, timeout: TimeInterval = 5.0) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if FileManager.default.fileExists(atPath: path) {
                return
            }
            RunLoop.current.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
        }
        XCTFail("Timed out waiting for socket at \(path)")
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
    }

    private func socketMode(at path: String) throws -> UInt16 {
        var fileInfo = stat()
        guard lstat(path, &fileInfo) == 0 else {
            throw posixError("lstat(\(path))")
        }
        return UInt16(fileInfo.st_mode & 0o777)
    }

    private func sendCommands(_ commands: [String], to socketPath: String) throws -> [String] {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw posixError("socket(AF_UNIX)")
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        let bytes = Array(socketPath.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < maxPathLen else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
            let cPath = UnsafeMutableRawPointer(pathPtr).assumingMemoryBound(to: CChar.self)
            cPath.initialize(repeating: 0, count: maxPathLen)
            for (index, byte) in bytes.enumerated() {
                cPath[index] = CChar(bitPattern: byte)
            }
        }

        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + 1)
        let connectResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            throw posixError("connect(\(socketPath))")
        }

        var responses: [String] = []
        for command in commands {
            try writeLine(command, to: fd)
            responses.append(try readLine(from: fd))
        }
        return responses
    }

    private func makeV2RequestLine(method: String, params: [String: Any]) throws -> String {
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": method,
            "params": params,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try XCTUnwrap(String(data: data, encoding: .utf8))
    }

    private func makeMovedRemotePTYSurface(
        in manager: TabManager
    ) throws -> (source: Workspace, destination: Workspace, panel: TerminalPanel, sessionID: String) {
        let source = manager.addWorkspace(select: true)
        let destination = manager.addWorkspace(select: false)
        let config = WorkspaceRemoteConfiguration(
            destination: "cmux-macmini",
            port: nil,
            identityFile: nil,
            sshOptions: [],
            localProxyPort: nil,
            relayPort: 64011,
            relayID: String(repeating: "a", count: 16),
            relayToken: String(repeating: "b", count: 64),
            localSocketPath: "/tmp/cmux-debug-test.sock",
            terminalStartupCommand: nil,
            preserveAfterTerminalExit: true
        )
        source.configureRemoteConnection(config, autoConnect: false)
        destination.configureRemoteConnection(config, autoConnect: false)

        let sourcePanelID = try XCTUnwrap(source.focusedTerminalPanel?.id)
        let destinationPaneID = try XCTUnwrap(destination.bonsplitController.allPaneIds.first)
        let sessionID = "moved-surface-session"
        let panel = try XCTUnwrap(
            source.newTerminalSplit(
                from: sourcePanelID,
                orientation: .horizontal,
                initialCommand: nil,
                remotePTYSessionID: sessionID
            )
        )
        let detached = try XCTUnwrap(source.detachSurface(panelId: panel.id))
        XCTAssertEqual(detached.remotePTYSessionID, sessionID)
        XCTAssertEqual(
            destination.attachDetachedSurface(detached, inPane: destinationPaneID, focus: false),
            panel.id
        )
        XCTAssertTrue(destination.isRemoteTerminalSurface(panel.id))

        return (source, destination, panel, sessionID)
    }

    private func decodeV2Envelope(_ raw: String) throws -> [String: Any] {
        let data = try XCTUnwrap(raw.data(using: .utf8))
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: data) as? [String: Any],
            "Expected JSON-RPC response object"
        )
    }

    private func handleV2Request(
        method: String,
        params: [String: Any]
    ) throws -> [String: Any] {
        let requestLine = try makeV2RequestLine(method: method, params: params)
        return try decodeV2Envelope(TerminalController.shared.handleSocketLine(requestLine))
    }

    private func assertUnsupportedWorkspaceWindowAlias(
        _ envelope: [String: Any],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(envelope["ok"] as? Bool, false, file: file, line: line)
        let error = try XCTUnwrap(envelope["error"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(error["code"] as? String, "invalid_params", file: file, line: line)
        let data = try XCTUnwrap(error["data"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(data["unsupported_param"] as? String, "window", file: file, line: line)
        XCTAssertEqual(data["supported_param"] as? String, "window_id", file: file, line: line)
    }

    private nonisolated func sendV2Request(
        method: String,
        params: [String: Any],
        to socketPath: String
    ) throws -> [String: Any] {
        let fd = try connect(to: socketPath)
        defer { Darwin.close(fd) }

        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": method,
            "params": params
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        guard let line = String(data: data, encoding: .utf8) else {
            throw NSError(domain: NSCocoaErrorDomain, code: 0, userInfo: [
                NSLocalizedDescriptionKey: "Failed to encode JSON-RPC request"
            ])
        }
        try writeLine(line, to: fd)

        let responseLine = try readLine(from: fd)
        let responseData = Data(responseLine.utf8)
        return try XCTUnwrap(
            try JSONSerialization.jsonObject(with: responseData) as? [String: Any],
            "Expected JSON-RPC response object"
        )
    }

    private func sendV2RequestAsync(
        method: String,
        params: [String: Any],
        to socketPath: String
    ) async throws -> [String: Any] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let response = try self.sendV2Request(
                        method: method,
                        params: params,
                        to: socketPath
                    )
                    continuation.resume(returning: response)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// v1 twin of `sendV2Request`: one connection, newline-delimited v1
    /// commands, one reply line each. Nonisolated so `sendV1CommandsAsync`
    /// can run it on a global queue while the main actor stays free.
    private nonisolated func sendV1Commands(_ commands: [String], to socketPath: String) throws -> [String] {
        let fd = try connect(to: socketPath)
        defer { Darwin.close(fd) }
        var responses: [String] = []
        for command in commands {
            try writeLine(command, to: fd)
            responses.append(try readLine(from: fd))
        }
        return responses
    }

    /// v1 twin of `sendV2RequestAsync`: main-lane v1 commands need the main
    /// thread free for their `DispatchQueue.main.sync` hop, so the blocking
    /// socket round-trip runs on a global queue and the main-actor test
    /// awaits the result.
    private func sendV1CommandsAsync(_ commands: [String], to socketPath: String) async throws -> [String] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try self.sendV1Commands(commands, to: socketPath))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private nonisolated func connect(to socketPath: String) throws -> Int32 {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw posixError("socket(AF_UNIX)")
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)

        let bytes = Array(socketPath.utf8)
        let maxPathLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard bytes.count < maxPathLen else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
        }

        withUnsafeMutablePointer(to: &addr.sun_path) { pathPtr in
            let cPath = UnsafeMutableRawPointer(pathPtr).assumingMemoryBound(to: CChar.self)
            cPath.initialize(repeating: 0, count: maxPathLen)
            for (index, byte) in bytes.enumerated() {
                cPath[index] = CChar(bitPattern: byte)
            }
        }

        let addrLen = socklen_t(MemoryLayout<sa_family_t>.size + bytes.count + 1)
        let connectResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                Darwin.connect(fd, sockaddrPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            let error = posixError("connect(\(socketPath))")
            Darwin.close(fd)
            throw error
        }
        return fd
    }

    private nonisolated func writeLine(_ command: String, to fd: Int32) throws {
        let payload = Array((command + "\n").utf8)
        var offset = 0
        while offset < payload.count {
            let wrote = payload.withUnsafeBytes { raw in
                Darwin.write(fd, raw.baseAddress!.advanced(by: offset), payload.count - offset)
            }
            guard wrote >= 0 else {
                throw posixError("write(\(command))")
            }
            offset += wrote
        }
    }

    private nonisolated func readLine(from fd: Int32) throws -> String {
        var buffer = [UInt8](repeating: 0, count: 1)
        var data = Data()

        while true {
            let count = Darwin.read(fd, &buffer, 1)
            guard count >= 0 else {
                throw posixError("read")
            }
            if count == 0 { break }
            if buffer[0] == 0x0A { break }
            data.append(buffer[0])
        }

        guard let line = String(data: data, encoding: .utf8) else {
            throw NSError(domain: NSCocoaErrorDomain, code: 0, userInfo: [
                NSLocalizedDescriptionKey: "Invalid UTF-8 response from socket"
            ])
        }
        return line
    }

    private func makeExistingAgentSocketPath() throws -> String {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cmux-agent-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent("agent.sock")
        XCTAssertTrue(
            FileManager.default.createFile(atPath: url.path, contents: Data()),
            "Expected to create \(url.path)"
        )
        return url.path
    }

    private nonisolated func posixError(_ operation: String) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(errno),
            userInfo: [NSLocalizedDescriptionKey: "\(operation) failed: \(String(cString: strerror(errno)))"]
        )
    }
}

/// Cross-thread reply capture for the worker-lane-while-main-blocked tests:
/// the background sender stores exactly once before signaling its semaphore,
/// and the main-actor test reads only after that signal. The lock makes the
/// handoff explicit instead of relying on the semaphore's happens-before
/// alone.
private final class WorkerLaneReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<[String], Error>?

    func store(_ result: Result<[String], Error>) {
        lock.lock()
        self.result = result
        lock.unlock()
    }

    func take() throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard let result else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ETIMEDOUT))
        }
        return try result.get()
    }
}


@Suite("Control handle ordinal persistence")
struct ControlHandleOrdinalPersistenceTests {
    @Test func firstUpgradedLaunchLeavesLegacyLowRefsUnknown() throws {
        let suite = "cmux-control-handle-legacy-floor-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ControlHandleOrdinalDefaultsStore(defaults: defaults)
        var registry = store.makeRegistry()
        let id = UUID()

        #expect(
            registry.ensureRef(kind: .surface, uuid: id)
                == "surface:\(ControlHandleOrdinalDefaultsStore.defaultMigrationFloor)"
        )
        #expect(registry.uuid(forRef: "surface:1") == nil)
    }

    @Test func aLaterLaunchStartsOutsideThePriorReservation() throws {
        let suite = "cmux-control-handle-ordinals-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstStore = ControlHandleOrdinalDefaultsStore(
            defaults: defaults,
            migrationFloor: 100,
            reservationSize: 3
        )
        var firstRegistry = firstStore.makeRegistry()
        let firstID = UUID()
        let firstRef = firstRegistry.ensureRef(kind: .surface, uuid: firstID)
        #expect(firstRef == "surface:100")

        let secondStore = ControlHandleOrdinalDefaultsStore(
            defaults: defaults,
            migrationFloor: 100,
            reservationSize: 3
        )
        var secondRegistry = secondStore.makeRegistry()
        let secondID = UUID()
        let secondRef = secondRegistry.ensureRef(kind: .surface, uuid: secondID)

        #expect(secondRef == "surface:103")
        #expect(secondRegistry.uuid(forRef: firstRef) == nil)
        #expect(secondRegistry.uuid(forRef: secondRef) == secondID)
    }

    @Test func exhaustingAReservationAdvancesTheNextLaunch() throws {
        let suite = "cmux-control-handle-ordinal-extension-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(testSuiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstStore = ControlHandleOrdinalDefaultsStore(
            defaults: defaults,
            migrationFloor: 200,
            reservationSize: 2
        )
        var firstRegistry = firstStore.makeRegistry()
        #expect(firstRegistry.ensureRef(kind: .surface, uuid: UUID()) == "surface:200")
        #expect(firstRegistry.ensureRef(kind: .surface, uuid: UUID()) == "surface:201")

        let secondStore = ControlHandleOrdinalDefaultsStore(
            defaults: defaults,
            migrationFloor: 200,
            reservationSize: 2
        )
        var secondRegistry = secondStore.makeRegistry()
        #expect(secondRegistry.ensureRef(kind: .surface, uuid: UUID()) == "surface:204")
    }
}
