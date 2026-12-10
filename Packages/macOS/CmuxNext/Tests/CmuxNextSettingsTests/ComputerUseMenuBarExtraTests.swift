import AppKit
import CmuxNextActions
@testable import CmuxNextSettings
import Testing

/// Computer Use lives in its own dedicated menu bar item (shown only while actively used) and
/// is never duplicated inside the main cmux menu bar menu.
@MainActor
struct ComputerUseMenuBarExtraTests {
    @MainActor
    private final class FakeHost: MenuBarExtraHost {
        var menuBarAccount: MenuBarMenuState.Account?
        var menuBarSignInBackend: String?
        var menuBarAvatar: NSImage?
        var menuBarAgentsWorking = 0
        var menuBarAgentsNeedingInput = 0
        var menuBarUpdateReady = false
        var menuBarShowsGlobalKey = false
        var menuBarComputerUseAvailable = true
        var menuBarComputerUseSessions: [MenuBarMenuState.ComputerUse.Session] = []
        var menuBarUnread: [MenuBarMenuState.Chat] = []
        var menuBarRunning: [MenuBarMenuState.Chat] = []
        func menuBarChatImage(_ chat: MenuBarMenuState.Chat) -> NSImage? { nil }
        func menuBarOpenChat(_ id: String) {}
        func menuBarResumeComputerUse(_ session: String) {}
        func menuBarShowComputerUseCursor(_ session: String) {}
    }

    @Test func mainMenuBarDoesNotDuplicateComputerUse() {
        _ = NSApplication.shared
        let host = FakeHost()
        host.menuBarComputerUseAvailable = true
        host.menuBarComputerUseSessions = [
            .init(id: "s1", agent: "Claude Code", appName: "Notes", bundleID: "com.apple.Notes", acting: true),
        ]
        let extra = MenuBarExtra(registry: ActionRegistry.standard(), icon: MenuBarIcon().image(), host: host)
        #expect(extra.state().computerUse == nil)
    }

    @Test func dedicatedItemShowsOnlyWhileActiveAndHidesWhenStoppedOrCleared() {
        _ = NSApplication.shared
        let host = FakeHost()
        host.menuBarComputerUseAvailable = true
        let extra = MenuBarExtra(registry: ActionRegistry.standard(), icon: MenuBarIcon().image(), host: host)
        defer {
            host.menuBarComputerUseSessions = []
            extra.computerUseActive = false
            extra.computerUseSessionsChanged()
        }

        // Idle: no dedicated item.
        extra.computerUseSessionsChanged()
        #expect(!extra.isComputerUseShown)

        // Active non-stopped session: dedicated item shows.
        host.menuBarComputerUseSessions = [
            .init(id: "s1", agent: "acpmux", appName: "cmux NIGHTLY", acting: false, stopped: false),
        ]
        extra.computerUseSessionsChanged()
        #expect(extra.isComputerUseShown)

        // All sessions stopped: dedicated item hides automatically.
        host.menuBarComputerUseSessions = [
            .init(id: "s1", agent: "acpmux", appName: "cmux NIGHTLY", acting: false, stopped: true),
        ]
        extra.computerUseActive = false
        extra.computerUseSessionsChanged()
        #expect(!extra.isComputerUseShown)

        // Active again, then cleared when task finishes: hides automatically.
        host.menuBarComputerUseSessions = [
            .init(id: "s2", agent: "acpmux", appName: "Calculator", acting: true, stopped: false),
        ]
        extra.computerUseActive = true
        extra.computerUseSessionsChanged()
        #expect(extra.isComputerUseShown)

        host.menuBarComputerUseSessions = []
        extra.computerUseActive = false
        extra.computerUseSessionsChanged()
        #expect(!extra.isComputerUseShown)
    }
}
