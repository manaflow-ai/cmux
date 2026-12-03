import XCTest

/// I17 (Aziz, 2026-12-03): "I dislike the banner which says The workspace has no folder on this Mac.
/// Open a terminal tab first. I found the app hanging here." A new Claude tab from the paged strip's
/// New Tab menu opens here at once (+NewTabNow); the Mac refuses it (mock:
/// `-cmux-mobile-mock-tab-fail`), and the refusal card shows over the chat with the keyboard up.
/// This measures whether the app stays responsive there: XCUI queries, typing, the edit menu, a send
/// and Try Again, each timed (`CMUX_I17_HANG`), and frames of the screen over 10 s.
final class NoFolderNewChatHangUITests: XCTestCase {
    static let refusal = "This workspace has no folder on the Mac. Open a terminal tab first."

    override func setUp() { continueAfterFailure = true }

    @MainActor func testNoFolderDark() throws { try run(appearance: "dark", size: nil) }
    @MainActor func testNoFolderLight() throws { try run(appearance: "light", size: nil) }
    @MainActor func testNoFolderLargestTextDark() throws {
        try run(appearance: "dark", size: "UICTContentSizeCategoryAccessibilityXXXL")
    }

    @MainActor
    private func run(appearance a: String, size: String?) throws {
        let tag = size == nil ? a : "\(a)-axxxl"
        var extra = ["-cmux-mobile-mock-create-delay", "1", "-cmux-mobile-mock-tab-fail", Self.refusal]
        if let size { extra += ["-UIPreferredContentSizeCategoryName", size] }
        let app = open(appearance: a, extra: extra)
        let strip = app.descendants(matching: .any)["tabs.strip"]
        XCTAssertTrue(strip.waitForExistence(timeout: 15), "strip\n\(app.debugDescription)")
        pause(1.5)
        let center = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: app.frame.midX, dy: strip.frame.midY))
        let menu = app.descendants(matching: .any)["tabs.newTabMenu"]
        XCTAssertTrue(rollToMenu(app, center: center, menu: menu), "menu")
        let picked = Date()
        app.buttons["tabs.newTabMenu.agent"].tap()
        let failure = app.descendants(matching: .any)["newTabNow.failure"]
        let failed = failure.waitForExistence(timeout: 6)
        record("CMUX_I17_HANG \(tag) step=card shown=\(failed) ms=\(ms(since: picked)) keyboard=\(app.keyboards.count > 0)")
        shot(app, "\(tag)-1-card-keyboard-up")
        XCTAssertTrue(failed, "the refusal card shows\n\(app.debugDescription)")

        // Cheap queries: each needs the app's main thread idle.
        var queries: [Int] = []
        for _ in 0..<5 {
            let t = Date()
            _ = app.staticTexts["newTabNow.reason"].exists
            queries.append(ms(since: t))
        }
        record("CMUX_I17_HANG \(tag) step=queries ms=\(queries)")

        // The composer: a tap, then a second tap for the edit menu (Paste / AutoFill), as on the phone.
        let field = app.textViews["chat.composer.field"]
        let fieldShown = field.waitForExistence(timeout: 3)
        var t = Date()
        if fieldShown { field.tap() }
        let tap1 = ms(since: t)
        pause(0.6)
        t = Date()
        if fieldShown { field.tap() }
        let tap2 = ms(since: t)
        pause(0.8)
        let editMenu = app.menuItems["Paste"].exists || app.buttons["Paste"].exists
        record("CMUX_I17_HANG \(tag) step=taps field=\(fieldShown) tap1ms=\(tap1) tap2ms=\(tap2) editMenu=\(editMenu)")
        shot(app, "\(tag)-2-edit-menu")

        // Frames for 10 s: does the screen still change (the caret blinks while the app runs)?
        let region = CGRect(x: 0, y: app.frame.height * 0.3, width: app.frame.width, height: app.frame.height * 0.35)
        var frames: [[UInt8]] = []
        var gaps: [Int] = []
        var last = Date()
        let start = Date()
        while Date().timeIntervalSince(start) < 10 {
            frames.append(gray(XCUIScreen.main.screenshot().image, region: region))
            gaps.append(ms(since: last))
            last = Date()
            pause(0.25)
        }
        let changes = zip(frames, frames.dropFirst()).filter { difference($0, $1) > 0.002 }.count
        record("CMUX_I17_HANG \(tag) step=frames count=\(frames.count) changed=\(changes) maxGapMs=\(gaps.max() ?? 0)")

        // Typing.
        t = Date()
        if fieldShown { field.typeText("fix the failing test") }
        let typed = ms(since: t)
        let value = (field.value as? String) ?? ""
        record("CMUX_I17_HANG \(tag) step=type ms=\(typed) landed=\(value.contains("failing"))")
        shot(app, "\(tag)-3-typed")

        // A send while the card shows: the local chat holds it for a Mac chat that never comes.
        let send = app.buttons["Send"].firstMatch
        let sendable = send.waitForExistence(timeout: 2) && send.isEnabled
        t = Date()
        if sendable { send.tap() }
        let sent = ms(since: t)
        pause(3)
        let queuedShown = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "failing test")).count
        record("CMUX_I17_HANG \(tag) step=send sendable=\(sendable) ms=\(sent) promptOnScreen=\(queuedShown) cardStill=\(failure.exists)")
        shot(app, "\(tag)-4-sent-while-refused")

        // Keyboard down.
        app.swipeDown()
        pause(1.0)
        record("CMUX_I17_HANG \(tag) step=keyboardDown keyboard=\(app.keyboards.count > 0) cardStill=\(failure.exists)")
        shot(app, "\(tag)-5-card-keyboard-down")

        // Try Again (the mock refuses only once): the Mac's chat takes over and gets the held prompt.
        let retry = app.buttons["newTabNow.retry"]
        t = Date()
        if retry.exists { retry.tap() }
        let retried = ms(since: t)
        var bound = false
        let waited = Date()
        while !bound, Date().timeIntervalSince(waited) < 6 {
            bound = activeID(app).map { !$0.hasPrefix("pending-") } ?? false
            if !bound { pause(0.2) }
        }
        record("CMUX_I17_HANG \(tag) step=retry ms=\(retried) bound=\(bound) boundMs=\(ms(since: waited)) cardGone=\(!failure.exists)")
        shot(app, "\(tag)-6-retried")
    }

    // MARK: Helpers (as PagedTabLandingUITests)

    @MainActor
    private func open(appearance: String, extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchEnvironment["CMUX_MOBILE_MOCK_STRIP"] = "1"
        app.launchArguments += ["-cmux-mobile-tab", "workspaces", "-cmux-mobile-no-restore", "-cmux-strip-probe",
                                "-cmuxMobile.settings.appearance", appearance,
                                "-cmuxMobile.settings.horizontalTabs", "<true/>"] + extra
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-strip"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "workspace row\n\(app.debugDescription)")
        row.tap()
        _ = app.descendants(matching: .any)["workspace.ws-strip"].waitForExistence(timeout: 15)
        return app
    }

    private func rollToMenu(_ app: XCUIApplication, center: XCUICoordinate, menu: XCUIElement) -> Bool {
        var tries = 0
        while !menu.exists, tries < 10 {
            center.press(forDuration: 0.02, thenDragTo: center.withOffset(CGVector(dx: -120, dy: 0)),
                         withVelocity: 2000, thenHoldForDuration: 0)
            _ = menu.waitForExistence(timeout: 1.2)
            tries += 1
        }
        return menu.exists
    }

    private func activeID(_ app: XCUIApplication) -> String? {
        app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'tabs.strip.chip.'")).allElementsBoundByIndex
            .first { $0.isSelected }?.identifier.replacingOccurrences(of: "tabs.strip.chip.", with: "")
    }

    private func ms(since date: Date) -> Int { Int(Date().timeIntervalSince(date) * 1000) }

    private func gray(_ image: UIImage, region: CGRect) -> [UInt8] {
        guard let cg = image.cgImage else { return [] }
        let s = image.scale
        let crop = CGRect(x: region.minX * s, y: region.minY * s, width: region.width * s, height: region.height * s).integral
        guard let part = cg.cropping(to: crop) else { return [] }
        let (w, h) = (90, 90)
        var data = [UInt8](repeating: 0, count: w * h)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? data : []
    }

    private func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        return Double(zip(a, b).filter { abs(Int($0) - Int($1)) > 12 }.count) / Double(a.count)
    }

    private var lines: [String] = []

    private func record(_ line: String) {
        print(line)
        lines.append(line)
    }

    override func tearDown() {
        if !lines.isEmpty {
            let a = XCTAttachment(string: lines.joined(separator: "\n"))
            a.name = "i17-measurements"
            a.lifetime = .keepAlways
            add(a)
        }
        super.tearDown()
    }

    private func pause(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    @MainActor
    private func shot(_ app: XCUIApplication, _ name: String) {
        let a = XCTAttachment(screenshot: app.screenshot())
        a.name = "i17-\(name)"
        a.lifetime = .keepAlways
        add(a)
    }
}
