import XCTest

/// Lane U (chat-zero trial branch only, never a PR): which arm a UI test run is in, read from the
/// app itself. Settings > Developer > Switches lists every switch with its current value; this
/// walks the page after a launch with `ZeroArm.arguments` and records each row
/// (`CMUX_ZERO_ARM name=value`), so a run's "off" and "on" are what the app stored, not what the
/// head's name says. The second test is the plant: it fails when the trial is on and passes when it
/// is off, by construction, so a run that reports no on-only failure has shown it can report one.
final class ZeroArmProofUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// The trial's fixes (`ZeroTrial.fixes` at da04b1ee83b9), by switch name.
    static let fixes = [
        "tabs.stillsOnOpen", "chat.cellFit", "chat.roomEdge", "chat.streamTail", "chat.streamEnd", "tabs.stillsAtRest",
        "workspaces.pageReads", "workspaces.scopeRead", "resources.diskRead", "chat.openLand", "chat.nativeKinds",
        "chat.editedCard", "chat.openArrival", "chat.openEmpty", "chat.relayoutHold", "chat.readerClamp",
        "tabs.pageInsets", "shell.tabBarApply",
    ]

    static var armIsOn: Bool { ZeroArm.arguments.contains("all") }

    /// Every switch row's value as the app shows it, and the trial pick's row says the head's arm.
    @MainActor func testStoredSwitchesMatchTheArm() {
        let rows = switchRows()
        let lines = rows.keys.sorted().map { "CMUX_ZERO_ARM \($0)=\(rows[$0] ?? "")" }
        for line in lines { print(line) }
        let text = XCTAttachment(string: "arm=\(Self.armIsOn ? "on" : "off") rows=\(rows.count)\n" + lines.joined(separator: "\n"))
        text.name = "zero-arm-switches"
        text.lifetime = .keepAlways
        add(text)
        let pick = rows["zero.fixes"] ?? "missing"
        XCTAssertTrue(pick.hasPrefix(Self.armIsOn ? "On" : "Off"), "the trial pick the app shows (\(pick)) is the arm's (\(Self.armIsOn ? "on" : "off"))")
        for name in Self.fixes {
            XCTAssertNotNil(rows[name], "the Switches page lists \(name)")
        }
    }

    /// The plant: true only with the trial off. In the on arm this test fails; nothing else is wrong then.
    @MainActor func testPlantFailsOnlyWithTheTrialOn() {
        let pick = switchRows()["zero.fixes"] ?? "missing"
        print("CMUX_ZERO_ARM plant zero.fixes=\(pick)")
        XCTAssertTrue(pick.hasPrefix("Off"), "PLANT (expected in the on arm): the trial pick is \(pick)")
    }

    /// Launches on the Switches page with the arm's arguments and reads every row, a half screen at a time.
    @MainActor private func switchRows() -> [String: String] {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES",
                                "-cmux-mobile-tab", "settings", "-cmux-mobile-settings-page", "devSwitches",
                                "-cmuxMobile.settings.appearance", "light"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        defer { app.terminate() }
        app.passFirstRunSetup()
        XCTAssertTrue(app.buttons["settings.devswitch.tabs.history"].waitForExistence(timeout: 30), "Switches page\n\(app.debugDescription)")
        var rows: [String: String] = [:]
        let reset = app.buttons["settings.devswitch.resetAll"]
        for _ in 0 ..< 60 {
            collect(app, into: &rows)
            if reset.exists, reset.isHittable { break }
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
            let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.30))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: 500, thenHoldForDuration: 0.3)
        }
        collect(app, into: &rows)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "zero-arm-switches-end"
        shot.lifetime = .keepAlways
        add(shot)
        return rows
    }

    @MainActor private func collect(_ app: XCUIApplication, into rows: inout [String: String]) {
        guard let root = try? app.snapshot() else { return }
        var stack: [XCUIElementSnapshot] = [root]
        while let node = stack.popLast() {
            let id = node.identifier
            if id.hasPrefix("settings.devswitch."), !id.hasPrefix("settings.devswitch.other."),
               id != "settings.devswitch.resetAll", id != "settings.devswitch.spinnerLab" {
                let name = String(id.dropFirst("settings.devswitch.".count))
                let value = (node.value as? String) ?? ""
                if !value.isEmpty || rows[name] == nil { rows[name] = value.isEmpty ? node.label : value }
            }
            stack.append(contentsOf: node.children)
        }
    }
}
