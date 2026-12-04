import XCTest

/// The Agent Chats list (Search Agent Chats) under its own top bar, on the gallery's fixed chats
/// (`-cmux-mobile-paged-lab agentchats:screen`, ``AgentChatsScreenGallery``): a working and a needs-you row,
/// the Filter menu open, Stop All Agents in the top bar, and its confirmation. Each state in light
/// and in dark, named `uistate~~7 Agent Chats~~<id>~~<look>`. A state that does not show is
/// attached as `uimiss~~…` with the reason, never a failure, so the same suite runs on the base
/// (Stop All Agents inside Filter) and on the change.
final class AgentChatsTopBarCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let group = "7 Agent Chats"

    private static func scenes(_ look: Look) -> [Scene] {
        let args = ["-cmux-mobile-paged-lab", "agentchats:screen", "-cmux-mobile-gallery-appearance", look.rawValue]
        func scene(_ id: String, _ reach: @escaping @MainActor (XCUIApplication) -> String?) -> Scene {
            Scene(group: group, id: id, args: args, signedIn: false, looks: [look], settle: 1.5, reach: reach)
        }
        return [
            // chat-1 works and chat-2 needs you (the gallery's first page).
            scene("list") { app in
                C.steps([{ C.wait(C.any(app, "agentChats.row.chat-1"), "working row") },
                         { C.wait(C.any(app, "agentChats.row.chat-2"), "needs-you row") }])
            },
            scene("filter-menu") { app in
                C.steps([{ C.wait(C.any(app, "agentChats.row.chat-1"), "chat rows") },
                         { C.tap(C.any(app, "agentChats.filter"), "Filter") },
                         { C.wait(app.buttons["Archived"].firstMatch, "Filter menu", timeout: 5) }])
            },
            // Stop All Agents' own place: the top bar (after), else inside Filter (before).
            scene("stop-all-confirm") { app in
                C.steps([{ C.wait(C.any(app, "agentChats.row.chat-1"), "chat rows") },
                         { Self.tapStopAll(app) },
                         { C.wait(C.label(app, contains: "Each agent stops its current turn"), "confirmation", timeout: 5) }])
            },
        ]
    }

    /// Stop All Agents where it is: a top bar button, or a row of the Filter menu.
    @MainActor
    private static func tapStopAll(_ app: XCUIApplication) -> String? {
        let bar = app.navigationBars.buttons["Stop All Agents"].firstMatch
        if bar.waitForExistence(timeout: 3), C.onScreen(bar) { return C.tap(bar, "Stop All Agents (top bar)") }
        return C.steps([{ C.tap(C.any(app, "agentChats.filter"), "Filter") },
                        { C.tap(app.buttons["Stop All Agents"].firstMatch, "Stop All Agents (Filter menu)", timeout: 5) }])
    }

    @MainActor
    func testAgentChatsTopBar() {
        capture(Self.scenes(.light) + Self.scenes(.dark))
    }
}
