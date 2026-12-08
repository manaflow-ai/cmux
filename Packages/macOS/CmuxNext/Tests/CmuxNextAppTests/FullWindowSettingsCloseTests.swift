import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextPages
@testable import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Issue #77120: when `window.settingsPresentation` is `"page"` (Full Window), Settings opens as a
/// top page over the parked workspace. Closing it via Cmd-W, Escape, `cmux.settings.close`
/// (`SettingsWindowService.closeTopPage`), or selecting a workspace in the sidebar must cleanly
/// dismiss Settings and restore the underlying workspace and its panes untouched. Switching
/// `window.settingsPresentation` back to `"tab"` and reopening Settings must transition back to a
/// pane tab rather than staying stuck in Full Window.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"), .closesItsWindows)
struct FullWindowSettingsCloseTests {
    private static func withSettingsApp(_ body: (AppServices, SettingsController) async throws -> Void) async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cn-fw-settings-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let configURL = dir.appendingPathComponent("cmux.json")
            try Data("{}".utf8).write(to: configURL)
            let settings = SettingsController(writer: TestSettingsWriter(), registry: services.registry, design: DesignSettings(), fileURL: configURL,
                                              managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
            await settings.reload()
            services.settings = settings
            try await body(services, settings)
        }
    }

    private static func setPresentation(_ value: String, settings: SettingsController) async throws {
        try await settings.setSetting(at: SettingsPresentationSetting.configPath, to: .string(value), by: .user)
        await settings.reload()
    }

    private static func openFullWindowSettings(_ services: AppServices, settings: SettingsController, in controller: WindowController) async throws {
        try await setPresentation("page", settings: settings)
        #expect(services.registry.perform("openSettings", invocation: ActionInvocation(origin: .user)))
        try #require(controller.shownTopPage == .page(.settings), "Settings did not open as a Full Window top page")
    }

    /// Cmd-W (`closeTab`) over Full Window Settings closes Settings and restores the parked
    /// workspace without closing any tab underneath.
    @Test func cmdWClosesFullWindowSettingsAndRestoresWorkspace() async throws {
        try await Self.withSettingsApp { services, settings in
            let controller = try #require(services.windows.active)
            let workspaceID = try #require(controller.state.workspaceID)
            let beforeTabs = Set(PasswordManagerRouteTests.tabs(services).map(\.id))

            try await Self.openFullWindowSettings(services, settings: settings, in: controller)
            #expect(services.settingsWindow.isShowingTopPage(in: controller))
            #expect(services.settingsWindow.isTopPage(nil))
            #expect(ActionTargetReasons.reason(for: "closeTab", invocation: ActionInvocation(origin: .user), in: services.registry) == nil)
            // Automation without a target stays refused so background scripts never close the user's Settings.
            #expect(ActionTargetReasons.reason(for: "closeTab", invocation: ActionInvocation(origin: .script), in: services.registry) != nil)

            _ = DebugKey.send(["key": .string("w"), "modifiers": .array([.string("cmd")])], services: services)
            #expect(services.keyRouter.lastInterception?.action == "closeTab")
            #expect(services.keyRouter.lastInterception?.ran == true)
            #expect(controller.shownTopPage == nil, "Cmd-W did not close Full Window Settings")
            #expect(controller.state.workspaceID == workspaceID)
            #expect(controller.content != nil, "underlying workspace content was not restored")
            #expect(Set(PasswordManagerRouteTests.tabs(services).map(\.id)) == beforeTabs, "Cmd-W closed an underlying tab")
            #expect(!services.settingsWindow.isTopPage(nil))
        }
    }

    /// Bare Escape outside the Settings web view (e.g. when focus is on the window/sidebar chrome)
    /// closes Full Window Settings; an active text field keeps Escape for itself.
    @Test func escapeOutsideWebViewClosesFullWindowSettingsAndRespectsTextFields() async throws {
        try await Self.withSettingsApp { services, settings in
            let controller = try #require(services.windows.active)
            let window = try #require(controller.window)
            try await Self.openFullWindowSettings(services, settings: settings, in: controller)

            let escape = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1,
                                                       windowNumber: window.windowNumber, context: nil,
                                                       characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                                       isARepeat: false, keyCode: ChordTracker.escapeKeyCode))

            // While an editable text view has focus, KeyRouter must not steal Escape from it.
            let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
            editor.isEditable = true
            window.contentView?.addSubview(editor)
            defer { editor.removeFromSuperview() }
            window.makeFirstResponder(editor)
            #expect(!services.keyRouter.closesFullWindowSettingsOnEscape(escape, in: window))
            #expect(controller.shownTopPage == .page(.settings))

            // With focus on the window chrome (not a text field and not inside the Settings web view), Escape closes Settings.
            window.makeFirstResponder(window)
            #expect(services.keyRouter.interceptKeyDown(escape, in: window))
            #expect(controller.shownTopPage == nil, "Escape did not close Full Window Settings")
            #expect(controller.content != nil)
        }
    }

    /// The Settings page's Back/Close button op (`cmux.settings.close`) closes Full Window Settings
    /// and restores the parked workspace.
    @Test func settingsPageCloseOpClosesFullWindowSettings() async throws {
        try await Self.withSettingsApp { services, settings in
            let controller = try #require(services.windows.active)
            try await Self.openFullWindowSettings(services, settings: settings, in: controller)

            let provider = SettingsPageProvider(settings: settings)
            provider.parts[SettingsFullWindowClosePart.op] = SettingsFullWindowClosePart { [weak services] in services?.settingsWindow.closeTopPage() ?? false }
            let reply = try await provider.call(SettingsFullWindowClosePart.op, params: .object([:]),
                                                context: PageCallContext(page: PageDescriptor.settings.id))
            #expect(reply == ["closed": .bool(true)])
            #expect(controller.shownTopPage == nil)
            #expect(controller.content != nil)
        }
    }

    /// Selecting a workspace in the sidebar (including the workspace parked under Full Window
    /// Settings) leaves Full Window Settings and restores that workspace.
    @Test func selectingWorkspaceInSidebarLeavesFullWindowSettings() async throws {
        try await Self.withSettingsApp { services, settings in
            let controller = try #require(services.windows.active)
            let workspaceID = try #require(controller.state.workspaceID)

            try await Self.openFullWindowSettings(services, settings: settings, in: controller)
            #expect(controller.shownTopPage == .page(.settings))

            // Clicking the same workspace that was parked underneath leaves Full Window Settings.
            services.windows.show(workspaceID: workspaceID, in: controller.state, from: .thisWindow)
            #expect(controller.shownTopPage == nil, "clicking the parked workspace did not leave Full Window Settings")
            #expect(controller.state.workspaceID == workspaceID)
            #expect(controller.content != nil)
        }
    }

    /// Switching `window.settingsPresentation` back from `"page"` to `"tab"` and reopening Settings
    /// leaves Full Window mode and opens Settings in a workspace tab instead of staying stuck.
    @Test func switchingBackToTabModeAndReopeningLeavesFullWindow() async throws {
        try await Self.withSettingsApp { services, settings in
            let controller = try #require(services.windows.active)
            try await Self.openFullWindowSettings(services, settings: settings, in: controller)
            #expect(controller.shownTopPage == .page(.settings))

            try await Self.setPresentation("tab", settings: settings)
            #expect(services.registry.perform("openSettings", invocation: ActionInvocation(origin: .user)))
            #expect(controller.shownTopPage == nil, "reopening Settings after switching to Tab mode stayed in Full Window")
            #expect(controller.content != nil)
            try await PasswordManagerRouteTests.until({ services.settingsWindow.window === controller.window },
                                                      report: { "Settings tab did not open in the workspace window" })
        }
    }
}
