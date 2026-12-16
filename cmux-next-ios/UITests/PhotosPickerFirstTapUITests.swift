import XCTest

/// Each composer builds its photo picker on the first Photos request, not on its first render
/// (`lazyPhotosPicker`). The system picker must still open on that first tap, from every composer that
/// offers it: the agent chat's + menu, the terminal's attach menu and the New Task sheet. One shot of
/// the open picker per composer, in light and dark.
final class PhotosPickerFirstTapUITests: UIStateCaptureCase {
    typealias C = UIStateCaptureCase

    /// The system picker's own chrome: its Photos / Collections switch and its "Select up to N" line. It runs out
    /// of process, but its elements are in the app's tree. Nothing else in the app shows either.
    @MainActor
    static func pickerChrome(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Collections' OR label BEGINSWITH 'Select up to'")).firstMatch
    }

    @MainActor
    static func pickerShown(_ app: XCUIApplication) -> String? {
        if pickerChrome(app).waitForExistence(timeout: 10) { return nil }
        print("PHOTOS-PICKER-TREE\n\(app.debugDescription)")
        return "the photo picker did not open on the first tap"
    }

    /// A menu item, tapped once the menu has finished opening.
    @MainActor
    static func menuItem(_ app: XCUIApplication, _ label: String) -> String? {
        let item = app.buttons[label].firstMatch
        guard item.waitForExistence(timeout: 10) else { return "no \(label) in the menu" }
        C.pause(0.8)
        return C.tap(item, label)
    }

    @MainActor
    func run(_ id: String, args: [String], env: [String: String] = [:], settle: Double = 6,
             open: @escaping @MainActor (XCUIApplication) -> String?) {
        for look in Look.allCases {
            XCUIDevice.shared.appearance = look.device
            XCUIDevice.shared.orientation = .portrait
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look.rawValue] + args
            for (key, value) in env { app.launchEnvironment[key] = value }
            app.launch()
            _ = app.wait(for: .runningForeground, timeout: 20)
            Self.pause(settle)
            pickTeamIfAsked(app)
            let miss = C.steps([
                { Self.pickerChrome(app).exists ? "the picker's chrome was there before the tap" : nil },
                { open(app) },
                { Self.pickerShown(app) },
            ])
            Self.pause(0.8)
            attachShot(group: "Photos picker, first tap", id: id, look: look, miss: miss)
            XCTAssertNil(miss, "\(id) (\(look.rawValue))")
            app.terminate()
        }
    }

    @MainActor
    func testAgentChatPlusMenu() {
        run("agent-chat", args: ["-cmux-mobile-demo", "disclosure-chat"]) { app in
            C.steps([
                { C.wait(app.navigationBars.buttons["More"].firstMatch, "chat", timeout: 30) },
                { let bar = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Reply to'")).firstMatch
                  if bar.waitForExistence(timeout: 10) { _ = C.tap(bar, "composer bar") }
                  return C.tap(app.buttons["Add"].firstMatch, "+ menu") },
                { Self.menuItem(app, "Photos") },
            ])
        }
    }

    @MainActor
    func testTerminalAttachMenu() {
        // On iOS 27.2 simulators the terminal attach menu stays open after XCUITest's Photo Library tap and no picker
        // shows, in light and dark, before and after the menu was made stable (`TerminalAttachMenu`); a plain touch on
        // the same row opens the picker there, and on iOS 26.5 this test passes. Kept, non-strict, so its shots stay
        // in the run and a fix shows up as a pass.
        let pre = XCTExpectedFailure.Options()
        pre.isStrict = false
        XCTExpectFailure("XCUITest's tap on the terminal attach menu's row is ignored on iOS 27.2 simulators", options: pre)
        run("terminal", args: ["-cmux-mobile-demo", "ws-terminal-armed"], settle: 7) { app in
            C.steps([
                { C.tap(C.any(app, "terminal.composer.attach"), "attach") },
                { Self.menuItem(app, "Photo Library") },
            ])
        }
    }

    @MainActor
    func testNewTaskAttach() {
        run("new-task", args: ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-fresh-task-setup", "-cmux-mobile-no-restore"]) { app in
            C.steps([
                { C.tap(C.any(app, "workspaces.newTask"), "New Task button") },
                { C.any(app, "taskComposer.prompt").waitForExistence(timeout: 10) ? nil : "composer did not open" },
                { let next = app.buttons["Continue"].firstMatch
                  if next.waitForExistence(timeout: 1.5), next.isHittable { next.tap() }
                  return nil },
                { C.tap(C.any(app, "taskComposer.attach"), "attach") },
                { C.tap(C.any(app, "taskComposer.addPhotos"), "Photos") },
            ])
        }
    }
}
