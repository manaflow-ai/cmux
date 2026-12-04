import XCTest

/// The permutation matrix of the app's most used screens, for audits that judge a screen in every
/// combination it can meet (Aziz, 2026-12-03: "you must try out all permutations of all features
/// (but you must start with the most significant ones)").
///
/// Screens, most significant first: terminal, agent chat, Workspaces, tabs, browser, Settings,
/// onboarding. Each screen runs at the Release defaults, and the ones a setting reshapes also run
/// with that setting changed:
/// - `ax`: Dynamic Type at its largest (Accessibility XXXL).
/// - `htabs-off`: Settings > Horizontal tabs off (a Release setting).
/// - `bottom`: the toolbar at the bottom (DEV switch `shell.toolbarPlacement`; Release is top).
/// - `qs-off`: quick slide off (DEV switch `tabs.quickSlide`; Release is the dock).
/// Every scene is captured light and dark; the device comes from the step (`device=`).
/// Shots are named `uistate~~<group>~~<screen>@<variant>~~<look>` (`UIStateCapture.swift`).
final class PermutationMatrixCaptureUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    private static let variants: [String: [String]] = [
        "release": [],
        "ax": ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"],
        "htabs-off": ["-cmuxMobile.settings.horizontalTabs", "<false/>"],
        "bottom": ["-devswitch.shell.toolbarPlacement", "bottom"],
        "qs-off": ["-devswitch.tabs.quickSlide", "off"],
    ]

    /// One screen in the variants listed, in that order.
    private func matrix(_ group: String, _ id: String, _ names: [String], args: [String] = [], env: [String: String] = [:],
                        signedIn: Bool = true, settle: Double = 2.5,
                        reach: @escaping @MainActor (XCUIApplication) -> String? = { _ in nil }) -> [Scene] {
        names.map { name in
            Scene(group: group, id: "\(id)@\(name)", args: args + (Self.variants[name] ?? []), env: env,
                  signedIn: signedIn, settle: settle, reach: reach)
        }
    }

    private static let all = ["release", "ax", "htabs-off", "bottom"]
    private static let page = ["release", "ax", "bottom"]
    private static let base = ["release", "ax"]

    private static let terminal = ["-cmux-mobile-demo", "ws-terminal-idle"]
    private static let chat = ["-cmux-mobile-demo", "disclosure-chat"]
    private static let list = ["-cmux-mobile-tab", "workspaces"]
    private static let strip = ["CMUX_MOBILE_MOCK_STRIP": "1", "CMUX_MOBILE_MOCK_STRIP_TABS": "12"]

    @MainActor
    func testMatrix1Terminal() {
        let g = "M1 Terminal"
        var s: [Scene] = []
        s += matrix(g, "idle-keyboard-down", Self.all, args: Self.terminal, settle: 6)
        s += matrix(g, "keyboard-up", Self.all, args: Self.terminal, settle: 6) { app in
            C.showKeyboard(app, field: app.textViews["terminal.composer.field"], "terminal composer")
        }
        s += matrix(g, "composer-open", Self.page, args: Self.terminal, settle: 6) { app in
            C.tap(app.buttons["terminal.key.composer"], "composer key")
        }
        s += matrix(g, "copy-mode", ["release"], args: Self.terminal, settle: 6) { app in
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.3)).press(forDuration: 1.2)
            return nil
        }
        s += matrix(g, "page-menu", ["release", "bottom"], args: Self.terminal, settle: 6) { app in
            C.tap(app.buttons["Page Menu"].firstMatch, "Page Menu")
        }
        s += matrix(g, "connecting", Self.base, args: ["-cmux-mobile-demo", "retry-terminal"], settle: 4)
        s += matrix(g, "offline-retry", ["release"], args: ["-cmux-mobile-recovery-gallery", "terminal"], settle: 3)
        capture(s)
    }

    @MainActor
    func testMatrix2AgentChat() {
        let g = "M2 Agent chat"
        var s: [Scene] = []
        s += matrix(g, "idle-history", Self.all, args: Self.chat, settle: 6)
        s += matrix(g, "keyboard-up-draft", Self.all, args: Self.chat, settle: 6) { app in
            C.steps([
                { C.wait(app.navigationBars.buttons["More"].firstMatch, "chat", timeout: 30) },
                { let bar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to'")).firstMatch
                  if bar.waitForExistence(timeout: 10) { _ = C.tap(bar, "composer bar") }
                  return C.showKeyboard(app, field: app.textViews["chat.composer.field"], "chat composer") },
                { app.typeText("Run the tests"); return nil },
            ])
        }
        s += matrix(g, "empty-chat", Self.page, args: ["-cmux-mobile-demo", "kbd-chat-empty"], settle: 6)
        s += matrix(g, "pending-question", Self.base, args: ["-cmux-mobile-demo", "kbd-chat"], settle: 6)
        s += matrix(g, "more-menu", ["release"], args: Self.chat, settle: 6) { app in
            C.tap(app.navigationBars.buttons["More"].firstMatch, "chat More", timeout: 30)
        }
        capture(s)
    }

    @MainActor
    func testMatrix3Workspaces() {
        let g = "M3 Workspaces"
        var s: [Scene] = []
        s += matrix(g, "list", Self.base, args: Self.list)
        s += matrix(g, "list-many", ["release"], args: Self.list,
                 env: ["CMUX_MOBILE_LIST_SCREEN": "workspaces", "CMUX_MOBILE_LIST_COUNT": "200", "CMUX_MOBILE_LIST_PASSES": "0"], settle: 4)
        s += matrix(g, "empty-connect-mac", Self.base, args: ["-cmux-mobile-demo", "connect-mac"])
        s += matrix(g, "first-launch-loading", ["release"], args: ["-cmux-mobile-demo", "retry-first-launch"], settle: 3)
        s += matrix(g, "load-failed", ["release"], args: ["-cmux-mobile-demo", "retry-workspaces"], settle: 3)
        s += matrix(g, "offline-banner", ["release"], args: Self.list + ["-cmux-mobile-banner-demo", "offline"])
        s += matrix(g, "row-menu", ["release"], args: Self.list) { app in
            C.longPress(app.buttons["workspace.row.ws-cmux"], "ws-cmux row")
        }
        s += matrix(g, "search", ["release"], args: Self.list) { app in
            app.swipeDown()
            return C.steps([{ C.showKeyboard(app, field: app.searchFields.firstMatch, "search field") }, { app.typeText("cmux"); return nil }])
        }
        s += matrix(g, "new-menu", ["release"], args: Self.list) { app in
            C.longPress(C.any(app, "workspaces.new"), "New Workspace button")
        }
        capture(s)
    }

    @MainActor
    func testMatrix4Tabs() {
        let g = "M4 Tabs and quick slide"
        let openStrip: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([
                { C.tap(app.buttons["workspace.row.ws-strip"], "ws-strip row", timeout: 30) },
                { C.wait(C.any(app, "tabs.strip"), "tab strip") },
            ])
        }
        let openGrid: @MainActor (XCUIApplication) -> String? = { app in
            C.steps([
                { C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") },
                { C.pause(1.5); return C.tap(app.buttons["Tabs"].firstMatch, "Tabs button") },
            ])
        }
        var s: [Scene] = []
        s += matrix(g, "strip-12", ["release", "ax", "bottom", "qs-off"], args: Self.list, env: Self.strip, reach: openStrip)
        s += matrix(g, "grid", Self.all, args: Self.list, reach: openGrid)
        s += matrix(g, "new-tab-menu", Self.page, args: Self.list) { app in
            C.steps([{ openGrid(app) }, { C.tap(app.buttons["New"].firstMatch, "New") }])
        }
        s += matrix(g, "card-menu", ["release"], args: Self.list) { app in
            C.steps([{ openGrid(app) }, { C.longPress(app.buttons.matching(NSPredicate(format: "label ENDSWITH ', tab'")).firstMatch, "a tab card") }])
        }
        capture(s)
    }

    @MainActor
    func testMatrix5Browser() {
        let g = "M5 Browser"
        var s: [Scene] = []
        s += matrix(g, "page", Self.all, args: Self.list) { app in
            C.steps([
                { C.tap(app.buttons["workspace.row.ws-cmux"], "ws-cmux row") },
                { C.pause(1.5); return C.tap(app.buttons["Tabs"].firstMatch, "Tabs") },
                { C.tap(app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'docs' AND label ENDSWITH ', tab'")).firstMatch, "docs card") },
            ])
        }
        s += matrix(g, "streamed-keyboard", Self.page, args: ["-cmux-mobile-browser-events", "empty"], settle: 5) { app in
            C.tap(C.any(app, "browser.keyboard"), "browser keyboard button")
        }
        s += matrix(g, "address-editing", Self.page, args: ["-cmux-mobile-browser-events", "empty"], settle: 5) { app in
            C.tap(app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Address' OR label BEGINSWITH 'Show toolbar'")).firstMatch, "address bar")
        }
        s += matrix(g, "page-menu", ["release"], args: ["-cmux-mobile-browser-events", "page-menu"], settle: 5)
        capture(s)
    }

    @MainActor
    func testMatrix6SettingsAndOnboarding() {
        let g = "M6 Settings and onboarding"
        let signedOut = ["CMUX_MOBILE_MOCK_AUTH": "1", "CMUX_MOBILE_CLEAR_AUTH": "1"]
        var s: [Scene] = []
        s += matrix(g, "settings-top", Self.base, args: ["-cmux-mobile-tab", "settings"])
        s += matrix(g, "settings-middle", Self.base, args: ["-cmux-mobile-demo", "settings-middle"], settle: 4)
        s += matrix(g, "settings-bottom", Self.base, args: ["-cmux-mobile-demo", "settings-bottom"], settle: 4)
        s += matrix(g, "settings-terminal", ["release"], args: ["-cmux-mobile-settings-page", "terminal"], settle: 3.5)
        s += matrix(g, "settings-composer", ["release"], args: ["-cmux-mobile-settings-page", "composer"], settle: 3.5)
        s += matrix(g, "settings-notifications", ["release"], args: ["-cmux-mobile-settings-page", "notifications"], settle: 3.5)
        s += matrix(g, "settings-devices", ["release"], args: ["-cmux-mobile-settings-page", "devices"], settle: 3.5)
        s += matrix(g, "settings-account", ["release"], args: ["-cmux-mobile-settings-page", "account"], settle: 3.5)
        s += matrix(g, "home", Self.base, args: ["-cmux-mobile-tab", "home"])
        s += matrix(g, "welcome", Self.base, env: signedOut, signedIn: false, settle: 6)
        capture(s)
    }
}
