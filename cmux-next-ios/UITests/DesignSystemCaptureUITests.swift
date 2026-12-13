import XCTest

/// The design-system proposal's before and after (cmux-next-ios/design/ios-design-system.md): every
/// screen the Developer > Design System switch touches, under `today` and under `prompt`, in light
/// and dark (`UIStateCapture.swift`). Run it per device size for the full matrix:
/// `cmux-next-ios-sim.sh test ui=DesignSystemCaptureUITests device=iPhone,17,Pro,Max`.
final class DesignSystemCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase
    private static let chat = ["-cmux-mobile-demo", "kbd-chat"]

    private static func brand(_ value: String) -> [String] { ["-devswitch.design.brand", value] }

    /// Opens the chat's composer and types a draft.
    @MainActor
    private static func draft(_ app: XCUIApplication) -> String? {
        C.steps([
            { let capsule = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
              if capsule.waitForExistence(timeout: 12) { _ = C.tap(capsule, "composer capsule") }
              return C.wait(app.textViews["chat.composer.field"].firstMatch, "composer field", timeout: 10) },
            { app.textViews["chat.composer.field"].firstMatch.typeText("Refactor the transport layer"); return nil },
        ])
    }

    @MainActor
    func testDesignSystemScreens() {
        var scenes: [Scene] = []
        for value in ["today", "prompt"] {
            let g = "Design system \(value)"
            let b = Self.brand(value)
            scenes += [
                Scene(group: g, id: "workspaces", args: ["-cmux-mobile-tab", "workspaces"] + b, settle: 7),
                Scene(group: g, id: "chat", args: Self.chat + b, settle: 8),
                Scene(group: g, id: "composer", args: Self.chat + b, settle: 8) { app in Self.draft(app) },
                Scene(group: g, id: "plus", args: Self.chat + b, settle: 8) { app in
                    C.steps([
                        { let capsule = app.descendants(matching: .any)["agentChat.composer.collapsed"].firstMatch
                          if capsule.waitForExistence(timeout: 12) { _ = C.tap(capsule, "composer capsule") }
                          return nil },
                        { C.tap(app.buttons["Add"].firstMatch, "+") },
                        { C.pause(1.2); return nil },
                    ])
                },
                Scene(group: g, id: "working", args: Self.chat + b, settle: 8) { app in
                    C.steps([
                        { Self.draft(app) },
                        { C.tap(app.buttons["Send"].firstMatch, "send") },
                        { C.pause(0.7); return nil },
                    ])
                },
                Scene(group: g, id: "settings", args: ["-cmux-mobile-tab", "settings"] + b, settle: 5),
                Scene(group: g, id: "settings-bottom", args: ["-cmux-mobile-demo", "settings-bottom"] + b, settle: 7),
            ]
        }
        capture(scenes)
    }
}
