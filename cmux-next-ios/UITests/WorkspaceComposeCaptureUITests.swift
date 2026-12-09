import XCTest

/// The New Workspace compose button (`WorkspaceComposeButton`, 2026-12-07, after Slack's): every
/// state of the + at the bottom right and the panel it morphs into, in light and dark
/// (`UIStateCapture.swift`).
/// Run per device (`device=`) for the sizes; the morph itself is in the step's video.
final class WorkspaceComposeCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let list = ["-cmux-mobile-tab", "workspaces"]
    private static let feed = ["-devswitch.features.feed", "on", "-cmux-mobile-tab", "feed"]
    private static let large = ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]

    @MainActor
    private static func open(_ app: XCUIApplication) -> String? {
        C.steps([
            { C.tap(C.any(app, "workspaces.new"), "New Workspace button") },
            { C.wait(C.any(app, "workspaces.compose.menu"), "compose menu", timeout: 5) },
            { C.pause(0.8); return nil },
        ])
    }

    @MainActor
    func testComposeButton() {
        let g = "Compose button"
        capture([
            // Closed: the glass + above the tab bar, no New Workspace in the top bar.
            Scene(group: g, id: "closed", args: Self.list),
            Scene(group: g, id: "open", args: Self.list) { app in Self.open(app) },
            Scene(group: g, id: "zz-glass-clear", args: Self.list + ["-composeGlass", "clear"]) { app in Self.open(app) },
            Scene(group: g, id: "zz-glass-clearTint", args: Self.list + ["-composeGlass", "clearTint"]) { app in Self.open(app) },
            Scene(group: g, id: "zz-glass-clearTintLight", args: Self.list + ["-composeGlass", "clearTintLight"]) { app in Self.open(app) },
            Scene(group: g, id: "open-by-hold", args: Self.list) { app in
                C.steps([
                    { C.longPress(C.any(app, "workspaces.new"), "New Workspace button") },
                    { C.wait(C.any(app, "workspaces.compose.menu"), "compose menu after a hold", timeout: 5) },
                    { C.pause(0.8); return nil },
                ])
            },
            Scene(group: g, id: "open-agent-chats", args: Self.list + ["-cmux-mobile-agent-chats"]) { app in Self.open(app) },
            Scene(group: g, id: "open-two-macs", args: Self.list + ["-cmux-mobile-mock-second-mac", "-cmux-mobile-agent-chats"]) { app in
                Self.open(app)
            },
            Scene(group: g, id: "submenu-agent-chat", args: Self.list + ["-cmux-mobile-agent-chats"]) { app in
                C.steps([{ Self.open(app) }, { C.tap(C.any(app, "workspaces.newAgentChatOn"), "New Agent Chat") }, { C.pause(0.6); return nil }])
            },
            Scene(group: g, id: "submenu-agent-workspace", args: Self.list) { app in
                C.steps([{ Self.open(app) }, { C.tap(C.any(app, "workspaces.newAgentWorkspace"), "New Agent Workspace") }, { C.pause(0.6); return nil }])
            },
            Scene(group: g, id: "submenu-open-recent", args: Self.list) { app in
                C.steps([{ Self.open(app) }, { C.tap(C.any(app, "workspaces.openRecent"), "Open Recent") }, { C.pause(0.6); return nil }])
            },
            Scene(group: g, id: "submenu-mac", args: Self.list + ["-cmux-mobile-mock-second-mac"]) { app in
                C.steps([{ Self.open(app) }, { C.tap(C.any(app, "workspaces.compose.mac"), "Mac row") }, { C.pause(0.6); return nil }])
            },
            Scene(group: g, id: "new-group-alert", args: Self.list) { app in
                C.steps([{ Self.open(app) }, { C.tap(C.any(app, "workspaces.newGroup"), "New Workspace Group…") },
                         { app.alerts.firstMatch.waitForExistence(timeout: 5) ? nil : "no New Workspace Group alert" }])
            },
            // A tap off the panel folds it back into the button (Slack's: the screen is not dimmed).
            Scene(group: g, id: "closed-by-scrim", args: Self.list) { app in
                C.steps([
                    { Self.open(app) },
                    { app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.2)).tap(); return nil },
                    { C.pause(0.8); return nil },
                    { C.any(app, "workspaces.compose.menu").exists ? "menu still open after a scrim tap" : nil },
                ])
            },
            // New Workspace, the capsule at the panel's bottom, makes one and opens it.
            Scene(group: g, id: "chose-new-workspace", args: Self.list) { app in
                C.steps([{ Self.open(app) }, { C.tap(C.any(app, "workspaces.compose.newWorkspace"), "New Workspace capsule") }, { C.pause(1.5); return nil }])
            },
            Scene(group: g, id: "chose-new-terminal", args: Self.list) { app in
                C.steps([{ Self.open(app) }, { C.tap(C.any(app, "workspaces.newTerminal"), "Terminal row") }, { C.pause(1.5); return nil }])
            },
            // No Mac to start on: the menu says why.
            Scene(group: g, id: "no-mac", args: Self.list + ["-cmux-mobile-mock-macs-offline", "YES"]) { app in Self.open(app) },
            // Feed has the same button and menu.
            Scene(group: g, id: "feed-closed", args: Self.feed),
            Scene(group: g, id: "feed-open", args: Self.feed) { app in Self.open(app) },
            // Accessibility text size.
            Scene(group: g, id: "open-large-text", args: Self.list + Self.large) { app in Self.open(app) },
            // A pushed page hides it.
            Scene(group: g, id: "hidden-on-workspace-page", args: Self.list) { app in
                C.steps([
                    { C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") },
                    { C.pause(1.5); return nil },
                    { C.any(app, "workspaces.new").exists ? "compose button shows over a workspace page" : nil },
                ])
            },
        ])
    }
}
