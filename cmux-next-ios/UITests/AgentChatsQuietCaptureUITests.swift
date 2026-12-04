import XCTest

/// Before/after frames for the Agent Chats list and a new agent chat (redundant-UI audit shell-06,
/// chat-09):
/// - the Chats list reading its first page again over the rows it kept (a reopened screen): no
///   "Updating…" line over rows that are already right;
/// - a new chat's empty state: "What should Claude do?" with no "<workspace> on <Mac>" line under
///   it (the top bar names the agent and the workspace).
final class AgentChatsQuietCaptureUITests: UIStateCaptureCase {
    @MainActor
    func testAgentChatsQuiet() {
        let g = "Agent chats quiet"
        capture([
            Scene(group: g, id: "chats-reread", args: ["-cmux-mobile-paged-screen", "agentchats:reread"], signedIn: false, settle: 4.0),
            // An agent tab bound to its chat but not started yet (the start-on-send demo's "bound"
            // script): the chat shows its new-chat prompt and the composer until the first send.
            Scene(group: g, id: "new-chat-empty", args: ["-cmux-mobile-demo", "start-on-send"],
                  env: ["CMUX_MOBILE_START_SCRIPT": "bound", "CMUX_MOBILE_START_PAUSE": "2"], settle: 6) { app in
                app.descendants(matching: .any)["agentChat.emptyState"].firstMatch.waitForExistence(timeout: 20)
                    ? nil : "no new-chat prompt"
            },
        ])
    }
}
