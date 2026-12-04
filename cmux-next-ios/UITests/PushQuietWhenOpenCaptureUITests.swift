import XCTest

/// A push for the agent chat the person is reading arrives while the app is in front (`willPresent`).
/// The screen already shows the message, so it shows no banner and plays no sound, as the Mac posts
/// none for the tab in focus. A push for another chat still banners. The push is synthetic: an
/// unsealed APNs body in the Worker's format, posted by the DEBUG simulator stand-in for the service
/// extension (`SimulatedServiceExtension`) a few seconds after launch, once the demo has the chat up.
/// - workspace-tab: Workspaces, the cmux workspace on its Claude tab (`kbd-tab`); the push is Claude's.
/// - home-chat: the same chat pushed on Home (`kbd-chat`); the push is Claude's.
/// - other-chat: the cmux workspace on its Claude tab; the push is Codex's in cmux.com (banners).
/// Each frame is taken when the banner shows, or once it had time to (the push lands about 8 s in).
final class PushQuietWhenOpenCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    /// An agent's finished turn on the mock Mac Studio, for `workspace`'s `tab`.
    static func push(workspace: String, tab: String, agent: String, body: String) -> String {
        let payload: [String: Any] = [
            "v": 2, "mac": "mac-studio", "macName": "Aziz's Mac Studio", "kind": "completed",
            "eventId": "quiet-\(tab)", "agent": agent, "workspace": workspace == "ws-cmux" ? "cmux" : "cmux.com",
            "workspaceId": workspace, "tabId": tab, "sessionId": "capture-\(tab)",
            "body": body, "postedAt": Int(Date().timeIntervalSince1970),
        ]
        let body: [String: Any] = ["aps": ["category": "CMUX_MOBILE_COMPLETED", "mutable-content": 1], "cmuxMobile": payload]
        let data = try! JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static let claude = push(workspace: "ws-cmux", tab: "t-claude", agent: "Claude", body: "Transport layer refactor is done.")
    static let codex = push(workspace: "ws-web", tab: "t-codex", agent: "Codex", body: "Pricing page layout fixed.")

    /// The push's banner over the app, looked up by its agent's name; waits up to `timeout`.
    @MainActor
    static func banner(_ agent: String, timeout: Double) -> Bool {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let match = NSPredicate(format: "label CONTAINS[c] %@", "\(agent) finished")
        return springboard.descendants(matching: .any).matching(identifier: "NotificationShortLookView").matching(match).firstMatch
            .waitForExistence(timeout: timeout)
    }

    /// A fresh simulator asks for notification permission first.
    @MainActor
    static func allowNotifications() {
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.buttons["Allow"].firstMatch
        if allow.waitForExistence(timeout: 4) { allow.tap() }
    }

    /// Opens the chat, lets the push land, and shoots when its banner shows (or once it would have).
    @MainActor
    func scene(_ id: String, demo: String, push: String, agent: String) -> Scene {
        Scene(group: "Push quiet when open", id: id, args: ["-cmux-mobile-demo", demo],
              env: ["CMUX_MOBILE_DEV_SERVICE_PUSH": push, "CMUX_MOBILE_DEV_SERVICE_PUSH_AFTER": "8"], settle: 1,
              reach: { app in
                  PushQuietWhenOpenCaptureUITests.allowNotifications()
                  // The chat's composer, open or collapsed: the chat is on screen.
                  let composer = app.descendants(matching: .any)
                      .matching(NSPredicate(format: "identifier IN %@", ["chat.composer.field", "agentChat.composer.collapsed"])).firstMatch
                  guard composer.waitForExistence(timeout: 20) else { return "no open chat" }
                  let shown = PushQuietWhenOpenCaptureUITests.banner(agent, timeout: 16)
                  print("PUSH-QUIET \(id) banner=\(shown)")
                  return nil
              })
    }

    @MainActor
    func testPushForTheOpenChat() {
        capture([
            scene("workspace-tab", demo: "kbd-tab", push: Self.claude, agent: "Claude"),
            scene("home-chat", demo: "kbd-chat", push: Self.claude, agent: "Claude"),
            scene("other-chat", demo: "kbd-tab", push: Self.codex, agent: "Codex"),
        ])
    }
}
