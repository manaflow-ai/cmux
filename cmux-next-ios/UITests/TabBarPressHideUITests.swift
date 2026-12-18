import UIKit
import XCTest

/// Aziz, 2026-12-06, iPhone 17 Pro Max, iOS 26.4.2, dark: the root tab bar's selected Workspaces
/// item (icon, badge, title) stayed drawn larger than at rest, clipped by its pill, until another
/// tab was picked. iOS 26 draws a pressed tab item larger (1.16x); the shell hid the bar
/// (`setTabBarHidden`, TabBarVisibilityEnforcer) when a page opened while a finger was still on
/// the selected item, and the item kept that size once the bar came back: 1.155x its resting
/// ink, his photo's 209 px against 181. The bar now waits for the lift and its release to settle
/// (TabBarTouchWatch, TabBarHold); with no finger on it, it hides at once, as before.
///
/// `CMUX_MOBILE_DEBUG_TABBAR_PRESS=open` (TabBarPressRig): 0.15 s into a press held on the bar,
/// the app opens a workspace page as a row tap does, as a link, a notification or the launch
/// restore can. `openprompt`: then the system's camera prompt comes up; `openaway`: then the app
/// leaves the screen (the Settings app), cancelling the touch. The check: each item's ink (the pixels unlike its pill) in a screenshot against the
/// same item at rest; the tab bar probe (`shell.tabbar.probe`) says whether the bar is drawn.
final class TabBarPressHideUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    /// A page opens under a press held on the selected Workspaces item, in every look (light and
    /// dark, with and without the badge): after the lift no bar is left on the page, and back on
    /// the list the item is drawn at its resting size. Every item at rest is attached first.
    @MainActor
    func testPageOpenedUnderAPressInEveryLook() {
        for dark in [true, false] {
            for badge in [true, false] {
                let look = (dark ? "dark" : "light") + (badge ? "-badge" : "-nobadge")
                let app = launch(dark: dark, rig: "open", badge: badge)
                var rest: Ink?
                for tab in ["Chief", "Settings", "Workspaces"] {
                    select(app, tab)
                    settle(1.5)
                    rest = measure(app, "\(look)-\(tab.lowercased())-rest", item: tab, reference: nil)
                }
                guard let rest else { XCTFail("\(look): no resting Workspaces item"); continue }
                app.tabBars.buttons["Workspaces"].press(forDuration: 1.0)
                settle(1.5)
                checkNoBarOnAPage(app, "\(look)-after-lift")
                leaveToList(app)
                check(app, "\(look)-workspaces-after", item: "Workspaces", rest: rest)
                app.terminate()
            }
        }
    }

    /// The press slides up off the bar and lets go over the page (no tap): the page stays, and the
    /// bar, kept while the finger was down, hides at the lift.
    @MainActor
    func testPressSlidOffTheBarHidesItOnThePage() {
        let app = launch(dark: true, rig: "open")
        guard let rest = measure(app, "slide-workspaces-rest", item: "Workspaces", reference: nil) else {
            XCTFail("no resting Workspaces item"); return
        }
        // Straight up from the item: a slide along the bar scrubs to the tab under the lift.
        let workspaces = app.tabBars.buttons["Workspaces"]
        let above = app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: workspaces.frame.midX, dy: app.frame.height * 0.55))
        workspaces.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 1.0, thenDragTo: above)
        settle(1.5)
        XCTAssertTrue(page(app).exists, "the page that opened under the press is up")
        checkNoBarOnAPage(app, "slide-after-lift")
        leaveToList(app)
        check(app, "slide-workspaces-after", item: "Workspaces", rest: rest)
        app.terminate()
    }

    /// No finger on the bar: a row tap opens the page and the hide never waits for the hold
    /// (`waited=0`; the fix adds no delay). The probe's `lag` (ms from the shell asking for the
    /// hide to the hide applied, the page's own first build included) is printed for the
    /// before/after comparison. Light and dark; back on the list the item rests.
    @MainActor
    func testPageOpenedWithNoFingerOnTheBarHidesItAtOnce() {
        for dark in [true, false] {
            let look = dark ? "dark" : "light"
            let app = launch(dark: dark, rig: nil)
            guard let rest = measure(app, "nofinger-\(look)-workspaces-rest", item: "Workspaces", reference: nil) else {
                XCTFail("\(look): no resting Workspaces item"); continue
            }
            let row = app.buttons["MobileWorkspaceRow-ws-cmux"].firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 30), "\(look): the ws-cmux row")
            row.tap()
            let state = probe(app)
            print("CMUX_TABBAR_PRESS nofinger \(look) \(state)")
            attachScreen("nofinger-\(look)-row-tap page=\(page(app).exists ? 1 : 0) \(state)")
            XCTAssertTrue(state.hasPrefix("gone"), "\(look): a row tap hides the bar at once: \(state)")
            if state.contains("held=") {  // the fix's probe (the base has no hold)
                XCTAssertTrue(state.contains("held=0"), "\(look): no finger on the bar, nothing held: \(state)")
                XCTAssertTrue(state.contains("waited=0"), "\(look): the hide did not wait for the hold: \(state)")
            }
            print("CMUX_TABBAR_PRESS nofinger \(look) lag \(Self.lag(state).map(String.init) ?? "-") ms")
            leaveToList(app)
            check(app, "nofinger-\(look)-workspaces-after", item: "Workspaces", rest: rest)
            app.terminate()
        }
    }

    /// The app leaves the screen during the press (it sends the person to the Settings app, as a
    /// call, Control Center or the app switcher would take the screen): the bar's hide still goes
    /// through, and back in the app the item rests once the bar is back. The simulator cancels
    /// the touch there on iOS 26.5 (`lift=cancelled`) and ends it on 27.2 (`lift=ended`); the kit's
    /// TabBarPressTests drive a cancelled touch directly.
    @MainActor
    func testCancelledPressStillHidesTheBar() {
        let app = launch(dark: true, rig: "openaway")
        guard let rest = measure(app, "cancel-workspaces-rest", item: "Workspaces", reference: nil) else {
            XCTFail("no resting Workspaces item"); return
        }
        app.tabBars.buttons["Workspaces"].press(forDuration: 1.5)
        settle(1)
        attachScreen("cancel-away")
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10), "back in the app")
        settle(1.5)
        let state = probe(app)
        print("CMUX_TABBAR_PRESS cancel \(state)")
        XCTAssertFalse(state.contains("held=1"), "the press that left the app holds nothing: \(state)")
        checkNoBarOnAPage(app, "cancel-back-in-the-app")
        leaveToList(app)
        check(app, "cancel-workspaces-after", item: "Workspaces", rest: rest)
        app.terminate()
    }

    /// The system's camera prompt comes up over the press (in the simulator the touch still ends
    /// as a lift): once the finger is up the bar hides, and the item rests once it is back.
    @MainActor
    func testSystemPromptOverAPressStillHidesTheBar() {
        XCUIApplication().resetAuthorizationStatus(for: .camera)
        let app = launch(dark: true, rig: "openprompt")
        guard let rest = measure(app, "prompt-workspaces-rest", item: "Workspaces", reference: nil) else {
            XCTFail("no resting Workspaces item"); return
        }
        app.tabBars.buttons["Workspaces"].press(forDuration: 1.5)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let deny = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Don'")).firstMatch
        let prompted = deny.waitForExistence(timeout: 5)
        attachScreen("prompt-up prompted=\(prompted ? 1 : 0) \(probe(app))")
        if prompted { deny.tap() }
        settle(1.5)
        checkNoBarOnAPage(app, "prompt-after")
        leaveToList(app)
        check(app, "prompt-workspaces-after", item: "Workspaces", rest: rest)
        app.terminate()
    }

    /// The press that a page opened under ends on Settings (the finger slid there): Settings is
    /// picked with its bar and rests; back on Workspaces its page is up with no bar, and the list's
    /// item rests.
    @MainActor
    func testPressThatEndsOnAnotherTab() {
        let app = launch(dark: true, rig: "open")
        select(app, "Settings")
        settle(1.5)
        let settingsRest = measure(app, "other-settings-rest", item: "Settings", reference: nil)
        select(app, "Workspaces")
        settle(1.5)
        guard let rest = measure(app, "other-workspaces-rest", item: "Workspaces", reference: nil) else {
            XCTFail("no resting Workspaces item"); return
        }
        app.tabBars.buttons["Workspaces"].press(forDuration: 1.0, thenDragTo: app.tabBars.buttons["Settings"])
        settle(1.5)
        let onSettings = probe(app)
        attachScreen("other-after-lift \(onSettings)")
        if app.tabBars.buttons["Settings"].isSelected {
            XCTAssertTrue(onSettings.hasPrefix("drawn"), "Settings keeps its bar: \(onSettings)")
            if let settingsRest { check(app, "other-settings-after", item: "Settings", rest: settingsRest) }
            select(app, "Workspaces")
            settle(1.5)
        }
        checkNoBarOnAPage(app, "other-back-on-workspaces")
        leaveToList(app)
        check(app, "other-workspaces-after", item: "Workspaces", rest: rest)
        app.terminate()
    }

    /// No page opens: taps between the tabs and presses held on them, light and dark, leave the
    /// bar up and each item at its resting size, as before.
    @MainActor
    func testPlainTapsAndPressesAreUnchanged() {
        for dark in [true, false] {
            let look = dark ? "dark" : "light"
            let app = launch(dark: dark, rig: nil)
            var rests: [String: Ink] = [:]
            for tab in ["Chief", "Settings", "Workspaces"] {
                select(app, tab)
                settle(1.5)
                rests[tab] = measure(app, "plain-\(look)-\(tab.lowercased())-rest", item: tab, reference: nil)
            }
            let steps: [(String, String, (XCUIElement) -> Void)] = [
                ("tap-settings", "Settings", { $0.tap() }),
                ("tap-workspaces", "Workspaces", { $0.tap() }),
                ("press-workspaces-selected", "Workspaces", { $0.press(forDuration: 1.0) }),
                ("press-chief", "Chief", { $0.press(forDuration: 1.0) }),
                ("press-chief-selected", "Chief", { $0.press(forDuration: 1.0) }),
                ("tap-workspaces-again", "Workspaces", { $0.tap() }),
            ]
            for (name, tab, act) in steps {
                act(app.tabBars.buttons[tab])
                settle(1.5)
                let state = probe(app)
                XCTAssertTrue(state.hasPrefix("drawn"), "\(look) \(name): the bar is up: \(state)")
                if let rest = rests[tab] { check(app, "plain-\(look)-\(name)", item: tab, rest: rest) }
            }
            app.terminate()
        }
    }

    // MARK: Steps

    @MainActor
    func launch(dark: Bool, rig: String?, badge: Bool = true) -> XCUIApplication {
        XCUIDevice.shared.appearance = dark ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        if let rig { app.launchEnvironment["CMUX_MOBILE_DEBUG_TABBAR_PRESS"] = rig }
        if !badge { app.launchEnvironment["CMUX_MOBILE_MOCK_NO_ATTENTION"] = "1" }
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-mobile-tabbar-probe",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light"]
        app.launch()
        app.passFirstRunSetup()
        XCTAssertTrue(app.tabBars.buttons["Workspaces"].waitForExistence(timeout: 30), "the tab bar")
        settle(2)
        return app
    }

    @MainActor
    func select(_ app: XCUIApplication, _ tab: String) {
        let button = app.tabBars.buttons[tab]
        if button.waitForExistence(timeout: 10) { button.tap() } else { XCTFail("no \(tab) tab") }
    }

    /// The tab bar probe: "drawn …" or "gone …" (TabBarProbe).
    @MainActor
    func probe(_ app: XCUIApplication) -> String {
        (app.staticTexts["shell.tabbar.probe"].firstMatch.value as? String) ?? "no probe"
    }

    /// The probe's `lag`: ms from the shell asking to hide the bar to the hide applied, the last time.
    static func lag(_ state: String) -> Int? {
        guard let range = state.range(of: #"lag=(\d+)"#, options: .regularExpression) else { return nil }
        return Int(state[range].dropFirst(4))
    }

    /// A workspace page (`workspace.ws-…`, never a row) is up.
    @MainActor
    func page(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier MATCHES 'workspace\\\\.ws-[a-z-]+'")).firstMatch
    }

    /// While a workspace page is up the bar is gone (it never stays on a page that hides it).
    @MainActor
    func checkNoBarOnAPage(_ app: XCUIApplication, _ name: String) {
        let state = probe(app)
        let onPage = page(app).exists
        attachScreen("\(name) page=\(onPage ? 1 : 0) \(state)")
        if onPage {
            XCTAssertTrue(state.hasPrefix("gone"), "\(name): a workspace page is up with the tab bar still on it: \(state)")
        } else {
            XCTAssertTrue(state.hasPrefix("drawn"), "\(name): the list is up without its tab bar: \(state)")
        }
    }

    /// Back from a workspace page to the list (the edge swipe, else Back), and the bar drawn again.
    @MainActor
    func leaveToList(_ app: XCUIApplication) {
        if page(app).exists {
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
            start.press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.45)),
                        withVelocity: .fast, thenHoldForDuration: 0)
            if !page(app).waitForNonExistence(timeout: 3) {
                let back = app.buttons["Back"].firstMatch
                if back.exists, back.isHittable { back.tap() }
            }
        }
        let deadline = Date().addingTimeInterval(8)
        while !probe(app).hasPrefix("drawn"), Date() < deadline { settle(0.3) }
        settle(1.5)
    }

    // MARK: Measure

    struct Ink { let width: CGFloat; let height: CGFloat }

    /// `item`, selected, against its resting ink: within 6 % (a press-sized item is 15.5 % wider).
    @MainActor
    func check(_ app: XCUIApplication, _ name: String, item: String, rest: Ink) {
        XCTAssertTrue(app.tabBars.buttons[item].isSelected, "\(name): \(item) is selected")
        guard let after = measure(app, name, item: item, reference: rest) else {
            XCTFail("\(name): no \(item) ink"); return
        }
        XCTAssertLessThan(after.width, rest.width * 1.06,
                          "\(name): the selected \(item) item is drawn \(after.width / rest.width)x its resting width")
    }

    /// The item's ink in a screenshot, in points; attaches the frame named "NAME rRATIO"
    /// (the ratio to `reference` in thousandths) with the probe.
    @MainActor
    func measure(_ app: XCUIApplication, _ name: String, item: String, reference: Ink?) -> Ink? {
        let button = app.tabBars.buttons[item]
        guard button.exists else { XCTFail("\(name): no \(item) button"); return nil }
        let frame = button.frame
        let shot = XCUIScreen.main.screenshot()
        let ink = Self.ink(shot.image, in: frame.insetBy(dx: 2, dy: 2), screenWidth: app.frame.width)
        let ratio = ink.flatMap { ink in reference.map { ink.width / $0.width } } ?? 1
        let line = String(format: "%@: %@ ink %.1fx%.1f pt, %.3fx rest; %@", name, item, ink?.width ?? -1, ink?.height ?? -1,
                          ratio, probe(app))
        print("CMUX_TABBAR_PRESS \(line)")
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "\(name) r\(Int((ratio * 1000).rounded()))"
        attachment.lifetime = .keepAlways
        add(attachment)
        return ink
    }

    @MainActor
    func attachScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The bounding box of the pixels that differ from the region's commonest colour, in points.
    static func ink(_ image: UIImage, in rect: CGRect, screenWidth: CGFloat) -> Ink? {
        guard let cg = image.cgImage, screenWidth > 0 else { return nil }
        let scale = CGFloat(cg.width) / screenWidth
        let px = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        guard let crop = cg.cropping(to: px) else { return nil }
        let w = crop.width, h = crop.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let drawn: Bool = data.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return nil }
        var counts: [Int: Int] = [:]
        for i in 0..<(w * h) {
            let key = Int(data[i * 4] >> 4) << 8 | Int(data[i * 4 + 1] >> 4) << 4 | Int(data[i * 4 + 2] >> 4)
            counts[key, default: 0] += 1
        }
        guard let mode = counts.max(by: { $0.value < $1.value })?.key else { return nil }
        let bg = [(mode >> 8 & 15) * 16 + 8, (mode >> 4 & 15) * 16 + 8, (mode & 15) * 16 + 8]
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let d = max(abs(Int(data[i]) - bg[0]), abs(Int(data[i + 1]) - bg[1]), abs(Int(data[i + 2]) - bg[2]))
                if d > 72 {
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        return Ink(width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxY - minY + 1) / scale)
    }
}

@MainActor
private func settle(_ seconds: TimeInterval) {
    _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
}
