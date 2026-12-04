import XCTest

/// PROOF HARNESS (grids-mem-cap, not for merge): the Artifacts browser with few and with more than
/// 1,000 items, from a terminal (Files and Links, fed by the mock shell's `find N`) and from a chat
/// (Files and Artifacts grid, the list rig's replayed turns, three files each), in light and in dark
/// (the app's own appearance setting: XCUIDevice.appearance is a no-op on macOS 27 hosts), and the
/// grid scrolled away and back (short: a few screens; long: far past the thumbnail cache), each
/// still attached as `uistate~~grids-mem-cap~~<id>~~<look>`. The step's video records it all.
final class GridsMemCapProofUITests: UIStateCaptureCase {
    private static let group = "grids-mem-cap"

    @MainActor func testA_TerminalFilesFew() { terminalFiles(paths: 0, id: "terminal-files-few") }
    @MainActor func testB_TerminalFilesMany() { terminalFiles(paths: 1200, id: "terminal-files-1200") }
    @MainActor func testC_ChatGridFew() { chatGrid(turns: 4, id: "chat-grid-few", scrollBack: false) }
    /// 100 turns (under the chat's 120-turn memory window, so none spill) naming 12 files each: about 1,300 artifacts.
    @MainActor func testD_ChatGridManyScrollBack() { chatGrid(turns: 100, files: 12, id: "chat-grid-1200", scrollBack: true) }

    // MARK: - Flows

    @MainActor
    private func launch(look: Look, args: [String], env: [String: String]) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", look.rawValue]
        app.launchArguments += args
        for (key, value) in env { app.launchEnvironment[key] = value }
        app.launch()
        _ = app.wait(for: .runningForeground, timeout: 20)
        pickTeamIfAsked(app)
        return app
    }

    @MainActor
    private func mark(_ label: String) {
        print("GRIDS-MEMCAP \(String(format: "%.3f", Date().timeIntervalSince1970)) \(label)")
    }

    @MainActor
    private func terminalFiles(paths: Int, id: String) {
        for look in Look.allCases {
            let app = launch(look: look, args: ["-CmuxMobileTerminalDemo", "-CmuxMobileTerminalDemoPhases", "artifactsflood",
                                                "-CmuxMobileTerminalDemoPaths", String(paths)], env: [:])
            let note = Self.any(app, "debug.terminal-demo")
            let opened = NSPredicate(format: "label BEGINSWITH 'flood.open'")
            let waited = XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: opened, object: note)], timeout: 90)
            let miss: String? = waited == .completed ? nil : "sheet never opened (\(note.exists ? note.label : "no note"))"
            print("GRIDS-MEMCAP \(id) \(look.rawValue) note=\(note.exists ? note.label : "-")")
            Self.pause(1)
            mark("\(id) \(look.rawValue) shot")
            attachShot(group: Self.group, id: id, look: look, miss: miss)
            // The sheet at its large detent (a drag up on a list at its top expands the sheet first).
            if miss == nil {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3)),
                           withVelocity: .slow, thenHoldForDuration: 0.3)
                Self.pause(1.2)
                attachShot(group: Self.group, id: id + "-large", look: look, miss: nil)
            }
            app.terminate()
        }
    }

    @MainActor
    private func chatGrid(turns: Int, files: Int = 3, id: String, scrollBack: Bool) {
        for look in Look.allCases {
            let app = launch(look: look, args: [], env: ["CMUX_MOBILE_LIST_SCREEN": "artifacts",
                                                         "CMUX_MOBILE_LIST_COUNT": String(turns),
                                                         "CMUX_MOBILE_LIST_PASSES": "0",
                                                         "CMUX_MOBILE_LIST_ARTIFACT_FILES": String(files)])
            let layout = Self.any(app, "artifacts.layout")
            var miss = Self.wait(layout, "the artifacts browser", timeout: 90)
            // The rig opens the grid; a browser that still shows the list gets the toggle.
            if miss == nil, layout.label == "Grid" { miss = Self.tap(layout, "layout toggle") }
            Self.pause(4)
            mark("\(id) \(look.rawValue) top")
            attachShot(group: Self.group, id: id, look: look, miss: miss)
            guard scrollBack, miss == nil else {
                app.terminate()
                continue
            }
            let window = app.windows.firstMatch
            // Short: three screens away (inside the thumbnail cache), then back to the top.
            mark("\(id) \(look.rawValue) short away")
            for _ in 0..<3 { drag(app, up: true) }
            Self.pause(1.5)
            attachShot(group: Self.group, id: id + "-short-away", look: look, miss: nil)
            mark("\(id) \(look.rawValue) short back")
            for _ in 0..<5 { drag(app, up: false) }
            attachShot(group: Self.group, id: id + "-short-back-0s", look: look, miss: nil)
            Self.pause(1)
            attachShot(group: Self.group, id: id + "-short-back-1s", look: look, miss: nil)
            // Long: far past the cache (32 MB, about 60 pictures), then back.
            mark("\(id) \(look.rawValue) long away")
            for _ in 0..<14 { window.swipeUp(velocity: .fast) }
            Self.pause(2)
            attachShot(group: Self.group, id: id + "-long-away", look: look, miss: nil)
            mark("\(id) \(look.rawValue) long back")
            for _ in 0..<18 { window.swipeDown(velocity: .fast) }
            for _ in 0..<3 { drag(app, up: false) }
            attachShot(group: Self.group, id: id + "-long-back-0s", look: look, miss: nil)
            Self.pause(1.5)
            attachShot(group: Self.group, id: id + "-long-back-1.5s", look: look, miss: nil)
            // A preview pushed over the grid (every tile on screen disappears), then back.
            mark("\(id) \(look.rawValue) open preview")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.27, dy: 0.38)).tap()
            Self.pause(2)
            attachShot(group: Self.group, id: id + "-preview", look: look, miss: nil)
            mark("\(id) \(look.rawValue) pop back")
            // The sheet's own back button (titled after the browser, or "Back"); the chat's, under the sheet, is not hittable.
            let back = ["Files and Artifacts", "Back", "BackButton"]
                .flatMap { name in
                    app.buttons.matching(NSPredicate(format: "identifier == %@ OR label == %@", name, name)).allElementsBoundByIndex
                }
                .first { $0.isHittable }
            if let back {
                back.tap()
            } else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)))
            }
            attachShot(group: Self.group, id: id + "-popped-0s", look: look, miss: nil)
            Self.pause(1)
            attachShot(group: Self.group, id: id + "-popped-1s", look: look, miss: nil)
            mark("\(id) \(look.rawValue) done")
            app.terminate()
        }
    }

    /// One finger drag of about two thirds of the screen, no fling.
    @MainActor
    private func drag(_ app: XCUIApplication, up: Bool) {
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
        let (from, to) = up ? (low, high) : (high, low)
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
    }
}
