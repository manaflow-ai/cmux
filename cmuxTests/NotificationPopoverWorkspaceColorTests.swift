import Foundation
import CmuxRemoteWorkspace
import Testing
import XCTest

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

/// The notifications popover shows each row's workspace color on the row's leading rail.
@MainActor
@Suite("Notification popover workspace colors", .serialized)
struct NotificationPopoverWorkspaceColorTests {
    /// The popover builds one id -> color index per render. It holds every requested workspace
    /// that has a color, across windows, and leaves out the ones without a color.
    @Test func workspaceColorIndexCoversEveryWindow() {
        let first = TabManager(autoWelcomeIfNeeded: false)
        let second = TabManager(autoWelcomeIfNeeded: false)
        let red = first.addWorkspace(title: "Red", autoWelcomeIfNeeded: false)
        let plain = first.addWorkspace(title: "Plain", autoWelcomeIfNeeded: false)
        let blue = second.addWorkspace(title: "Blue", autoWelcomeIfNeeded: false)
        let unrequested = second.addWorkspace(title: "Unrequested", autoWelcomeIfNeeded: false)
        first.setTabColor(tabId: red.id, color: "#C0392B")
        second.setTabColor(tabId: blue.id, color: "#2980B9")
        second.setTabColor(tabId: unrequested.id, color: "#27AE60")

        let appDelegate = AppDelegate()
        let firstWindow = appDelegate.registerMainWindowContextForTesting(tabManager: first)
        let secondWindow = appDelegate.registerMainWindowContextForTesting(tabManager: second)
        defer {
            appDelegate.unregisterMainWindowContextForTesting(windowId: firstWindow)
            appDelegate.unregisterMainWindowContextForTesting(windowId: secondWindow)
        }

        let colors = appDelegate.workspaceColorHexByTabId(for: [red.id, plain.id, blue.id, UUID()], originColorsEnabled: false)
        #expect(colors.count == 2)
        #expect(colors[red.id] == red.customColor)
        #expect(colors[blue.id] == blue.customColor)
    }

    @Test func remoteOriginColorRequiresTheSettingAndYieldsToManualColor() throws {
        let manager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = manager.addWorkspace(title: "Remote", autoWelcomeIfNeeded: false)
        let destination = "dev@example.test"
        workspace.remoteConfiguration = WorkspaceRemoteConfiguration(
            destination: destination,
            port: nil,
            identityFile: nil,
            sshOptions: [],
            localProxyPort: nil,
            relayPort: nil,
            relayID: nil,
            relayToken: nil,
            localSocketPath: nil,
            terminalStartupCommand: nil
        )
        let app = AppDelegate()
        let window = app.registerMainWindowContextForTesting(tabManager: manager)
        defer { app.unregisterMainWindowContextForTesting(windowId: window) }
        let origin = try #require(app.remoteTmuxController.hostColorRegistry.colorHex(for: destination))
        #expect(app.workspaceColorHexByTabId(for: [workspace.id], originColorsEnabled: false).isEmpty)
        #expect(app.workspaceColorHexByTabId(for: [workspace.id], originColorsEnabled: true)[workspace.id] == origin)

        workspace.setCustomColor("#C0392B")
        #expect(app.workspaceColorHexByTabId(for: [workspace.id], originColorsEnabled: true)[workspace.id] == "#C0392B")
    }

    @Test func activeWorkspacePresentationTracksColorOnlyChanges() async {
        let manager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = manager.addWorkspace(title: "Colored", autoWelcomeIfNeeded: false)
        let app = AppDelegate()
        let window = app.registerMainWindowContextForTesting(tabManager: manager)
        defer { app.unregisterMainWindowContextForTesting(windowId: window) }
        let input = NotificationWorkspacePresentation.Input(workspaceIds: [workspace.id], originColorsEnabled: false)
        let recolored = XCTestExpectation(description: "Workspace snapshot recolors")
        let observer = Task { @MainActor in
            var previous: NotificationWorkspacePresentation?
            await input.observe(app: app) { next in
                defer { previous = next }
                if previous == nil {
                    #expect(next.colors[workspace.id] == nil)
                    workspace.setCustomColor("#C0392B")
                } else if previous?.colors[workspace.id] == nil, next.colors[workspace.id] == "#C0392B" {
                    #expect(previous?.titles == next.titles)
                    recolored.fulfill()
                }
            }
        }
        let result = await XCTWaiter.fulfillment(of: [recolored], timeout: 5)
        observer.cancel()
        await observer.value
        #expect(result == .completed)
    }

    /// An open popover recolors a row when its workspace's color changes, so a change has to be
    /// announced. Setting the same color again announces nothing.
    @Test func changingAWorkspaceColorIsAnnounced() {
        let manager = TabManager(autoWelcomeIfNeeded: false)
        let workspace = manager.addWorkspace(title: "Colored", autoWelcomeIfNeeded: false)
        let announced = AnnouncedWorkspaceIds()
        let token = NotificationCenter.default.addObserver(
            forName: .workspaceColorDidChange, object: nil, queue: nil
        ) { notification in
            if let id = notification.userInfo?[GhosttyNotificationKey.tabId] as? UUID { announced.ids.append(id) }
        }
        defer { NotificationCenter.default.removeObserver(token) }

        manager.setTabColor(tabId: workspace.id, color: "#C0392B")
        manager.setTabColor(tabId: workspace.id, color: "#C0392B")
        manager.setTabColor(tabId: workspace.id, color: nil)

        #expect(announced.ids == [workspace.id, workspace.id])
    }
}

/// Collects the workspace ids a notification observer saw. Unchecked: the observer runs
/// synchronously on the posting (main) thread, the same thread the test reads it from.
private final class AnnouncedWorkspaceIds: @unchecked Sendable {
    var ids: [UUID] = []
}
