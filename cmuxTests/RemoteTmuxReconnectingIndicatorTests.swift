import CmuxSidebar
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// A mirrored session's panes freeze while its connection reconnects. A short drop
/// should pass unannounced; a long one should say so on the sidebar row.
@MainActor
@Suite struct RemoteTmuxReconnectingIndicatorTests {
    private let key = Workspace.remoteTmuxReconnectingStatusKey

    private func visibleEntry(in workspace: Workspace) -> SidebarStatusEntry? {
        workspace.sidebarStatusEntriesInDisplayOrder().first { $0.key == key }
    }

    /// The delay counts from when the reconnect began, not from when the presentation task first
    /// runs: a main actor busy when the row was scheduled must not push it later by that long.
    @Test(.timeLimit(.minutes(1))) func aPresentationThatStartsLateStillShowsAtTheDelay() async throws {
        let workspace = Workspace()
        let start = ContinuousClock.now
        var clock = start
        let indicator = RemoteTmuxReconnectingIndicator(delay: .seconds(3_600), now: { clock })

        indicator.connectionStateChanged(.reconnecting, reconnectingSince: start, workspace: workspace)
        // The whole delay passes before the presentation task gets the main actor.
        clock = start + .seconds(3_600)
        let presentation = try #require(indicator.pendingPresentation)
        // A presentation that waits the whole delay again is cancelled at the time limit, so the
        // test fails instead of hanging.
        await withTaskCancellationHandler {
            await presentation.value
        } onCancel: {
            presentation.cancel()
        }

        #expect(visibleEntry(in: workspace) != nil, "the row waited out the delay again after the task started")
        indicator.clear(workspace: workspace)
    }

    @Test func aReconnectThatRecoversBeforeTheDelayShowsNothing() async throws {
        let workspace = Workspace()
        let indicator = RemoteTmuxReconnectingIndicator(delay: .seconds(60))

        indicator.connectionStateChanged(.reconnecting, reconnectingSince: nil, workspace: workspace)
        let presentation = try #require(indicator.pendingPresentation)
        #expect(visibleEntry(in: workspace) == nil)

        indicator.connectionStateChanged(.connected, reconnectingSince: nil, workspace: workspace)
        await presentation.value

        #expect(indicator.pendingPresentation == nil)
        #expect(visibleEntry(in: workspace) == nil)
    }

    @Test func aLongReconnectShowsReconnectingUntilTheConnectionIsBack() async throws {
        let workspace = Workspace()
        let indicator = RemoteTmuxReconnectingIndicator(delay: .milliseconds(10))

        indicator.connectionStateChanged(.reconnecting, reconnectingSince: nil, workspace: workspace)
        await indicator.pendingPresentation?.value

        let entry = try #require(visibleEntry(in: workspace))
        #expect(!entry.value.isEmpty)
        #expect(entry.icon == "arrow.triangle.2.circlepath")
        #expect(!workspace.sessionSnapshot(includeScrollback: false).statusEntries.contains { $0.key == key })

        // Each failed attempt reports reconnecting again; the row keeps its one entry.
        indicator.connectionStateChanged(.reconnecting, reconnectingSince: nil, workspace: workspace)
        #expect(indicator.pendingPresentation == nil)
        #expect(visibleEntry(in: workspace) == entry)

        indicator.connectionStateChanged(.connected, reconnectingSince: nil, workspace: workspace)
        #expect(visibleEntry(in: workspace) == nil)
    }

    @Test func aSessionThatEndsWhileReconnectingDropsTheEntry() async throws {
        let workspace = Workspace()
        let indicator = RemoteTmuxReconnectingIndicator(delay: .milliseconds(10))

        indicator.connectionStateChanged(.reconnecting, reconnectingSince: nil, workspace: workspace)
        await indicator.pendingPresentation?.value
        #expect(visibleEntry(in: workspace) != nil)

        indicator.connectionStateChanged(.ended, reconnectingSince: nil, workspace: workspace)
        #expect(visibleEntry(in: workspace) == nil)
    }

    /// The delay counts from when the connection began reconnecting, not from when the indicator
    /// heard about it, so a reconnect already past the delay shows at once.
    @Test func aReconnectAlreadyPastTheDelayShowsAtOnce() async throws {
        let workspace = Workspace()
        let indicator = RemoteTmuxReconnectingIndicator(delay: .seconds(60))

        indicator.connectionStateChanged(
            .reconnecting, reconnectingSince: .now - .seconds(61), workspace: workspace
        )
        await indicator.pendingPresentation?.value

        #expect(visibleEntry(in: workspace) != nil)
    }

    /// A mirror can attach to a source that is already reconnecting, such as a session opened
    /// while a shared stream is down. No state change arrives until the drop ends, so the mirror
    /// has to start the indicator from the state it finds.
    @Test func aMirrorAttachedDuringAReconnectStartsTheIndicator() throws {
        let manager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = try #require(manager.selectedWorkspace)
        workspace.isRemoteTmuxMirror = true
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "reconnecting-attach.test"), sessionName: "work"
        )
        connection.beginReconnecting()
        defer { connection.stop() }
        try #require(connection.connectionState == .reconnecting)
        #expect(connection.reconnectingSince != nil)

        let mirror = RemoteTmuxSessionMirror(
            host: connection.host, sessionName: "work", connection: connection,
            tabManager: manager, workspace: workspace
        )
        defer {
            mirror.detachObserver()
            workspace.teardownAllPanels()
        }

        #expect(mirror.reconnectingIndicator.pendingPresentation != nil)
    }

    /// While the connection reconnects, it alone decides the row. A report through the status API
    /// can neither replace nor clear it. PID cleanup and sidebar reset remove reported metadata
    /// while leaving the already-visible reconnect row in place. Detaching removes it.
    @Test func theRowFollowsTheConnectionThroughStatusWritesResetsAndDetach() async throws {
        let manager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = try #require(manager.selectedWorkspace)
        workspace.isRemoteTmuxMirror = true
        let connection = RemoteTmuxControlConnection(
            host: RemoteTmuxHost(destination: "reconnecting-reset.test"), sessionName: "work"
        )
        connection.beginReconnecting()
        defer { connection.stop() }
        connection.reconnectingSince = .now - .seconds(61)
        let mirror = RemoteTmuxSessionMirror(
            host: connection.host, sessionName: "work", connection: connection,
            tabManager: manager, workspace: workspace
        )
        defer {
            mirror.detachObserver()
            workspace.teardownAllPanels()
        }
        await mirror.reconnectingIndicator.pendingPresentation?.value
        let entry = try #require(visibleEntry(in: workspace))

        workspace.setStatusEntry(SidebarStatusEntry(key: key, value: "Connected"), key: key, panelId: nil)
        #expect(visibleEntry(in: workspace) == entry, "a report replaced the Reconnecting row")
        workspace.clearStatusEntry(key: key, panelId: nil)
        #expect(visibleEntry(in: workspace) == entry, "a report cleared the Reconnecting row")

        _ = workspace.clearAgentPID(key: key, clearStatus: true, refreshPorts: false)
        #expect(visibleEntry(in: workspace) == entry, "PID cleanup cleared the Reconnecting row")

        let reportKey = "reconnect-test-report"
        workspace.setStatusEntry(SidebarStatusEntry(key: reportKey, value: "Report"), key: reportKey, panelId: nil)
        #expect(workspace.statusEntries[reportKey] != nil)
        workspace.resetSidebarContext(reason: "test")
        #expect(workspace.statusEntries[reportKey] == nil)
        #expect(visibleEntry(in: workspace) == entry, "a reset cleared the Reconnecting row")
        #expect(mirror.reconnectingIndicator.pendingPresentation == nil)

        mirror.detachObserver()
        #expect(visibleEntry(in: workspace) == nil)
    }
}
