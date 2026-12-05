import XCTest

/// Settings → Connection, top to bottom (Aziz, 2026-12-05, T32: "This status section should go at the
/// very last row. mode selection should be first."): the mode picker (Built-in, Tailscale only) is the
/// page's first section and Status (each connected Mac's path, round trip, keystroke echo and
/// candidates, with its footer) is its last, below every setting and, in this DEBUG build, below the
/// Developer section too. Before, Status came first and pushed the picker down by most of a screen
/// with two Macs linked.
///
/// Mock data with a fixed link report (`-cmux-mobile-link-report-demo`, LinkOverlayHost.applyLaunchDemo),
/// light and dark, in each state the page has:
/// - one Mac linked (Direct LAN), and two (Direct LAN and a TURN relay, each block under its Mac's name);
/// - no Mac linked, as with every Mac offline: no Status section, the picker still first;
/// - Tailscale only chosen: its Tailscale section right under the picker, Status still last;
/// - the largest accessibility text size, where every row wraps.
///
/// Each case drags the page from top to bottom, notes where each section's first element shows up,
/// and compares that order with the page's. A screenshot per screen (`<case>-<look>-<n>`).
///
///     scripts/ios-live/ios-live test test ui=ConnectionSectionOrderUITests video
final class ConnectionSectionOrderUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    @MainActor func testOneMacLinkedLightAndDark() {
        for look in ["light", "dark"] { check("one-mac", look, demo: "direct-lan") }
    }

    @MainActor func testTwoMacsLinkedLightAndDark() {
        for look in ["light", "dark"] { check("two-macs", look, demo: "two") }
    }

    @MainActor func testNoMacLinkedLightAndDark() {
        for look in ["light", "dark"] { check("no-mac", look, demo: nil) }
    }

    @MainActor func testTailscaleOnlyLightAndDark() {
        for look in ["light", "dark"] { check("tailscale", look, demo: "two", transport: "tailscale") }
    }

    @MainActor func testLargestTextTwoMacs() {
        check("largest-text", "light", demo: "two",
              extra: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
    }

    // MARK: The page's order

    /// The sections' first elements in the page's order: the picker first, Status last.
    static func expectedOrder(linked: Bool, tailscale: Bool) -> [String] {
        var order = ["Built-in", "Tailscale only", "picker footer"]
        if tailscale { order.append("Tailscale section") }
        order += ["Ultra mode", "Align keepalives", "Agent CLI Screen Changes", "Developer", "Browser video on channel"]
        if linked { order += ["Status header", "Status rows", "Status footer"] }
        return order
    }

    /// The section element a snapshot node is, if any.
    static func anchor(_ node: XCUIElementSnapshot) -> String? {
        switch node.identifier {
        case "settings.transport.wireguard": return "Built-in"
        case "settings.transport.tailscale": return "Tailscale only"
        case "settings.transport.tailscale.status": return "Tailscale section"
        case "settings.transport.ultra": return "Ultra mode"
        case "settings.transport.alignKeepalives": return "Align keepalives"
        case "settings.transport.agentCLIHybrid": return "Agent CLI Screen Changes"
        // The DEBUG Developer section's first row.
        case "settings.transport.details": return "Developer"
        case "settings.transport.browserVideoOnChannel": return "Browser video on channel"
        case let id where id.hasPrefix("settings.transport.connection."): return "Status rows"
        default: break
        }
        if node.label == "Status" { return "Status header" }
        if node.label.hasPrefix("A direct path reaches your Mac") { return "Status footer" }
        if node.label.hasSuffix("Switching reconnects to your Macs.") { return "picker footer" }
        return nil
    }

    // MARK: Helpers

    @MainActor
    private func check(_ name: String, _ look: String, demo: String?, transport: String = "wireguard", extra: [String] = []) {
        let label = "\(name)-\(look)"
        var args = ["-cmuxMobile.settings.transport", transport]
        if let demo { args += ["-cmux-mobile-link-report-demo", demo] }
        let app = launch(look, extra: args + extra)
        let picker = app.descendants(matching: .any)["settings.transport.wireguard"].firstMatch
        guard picker.waitForExistence(timeout: 30) else {
            XCTFail("\(label): the Connection page\n\(app.debugDescription)")
            attach(app, "\(label)-missing")
            app.terminate()
            return
        }
        if demo != nil {
            XCTAssertTrue(app.staticTexts["Status"].firstMatch.waitForExistence(timeout: 10)
                          || app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.transport.connection.")).firstMatch.waitForExistence(timeout: 5),
                          "\(label): the demo link report shows a Status section somewhere on the page")
        }
        let order = walk(app, label)
        let expected = Self.expectedOrder(linked: demo != nil, tailscale: transport == "tailscale")
        XCTAssertEqual(order.first, "Built-in", "\(label): the mode picker is the page's first section (order \(order))")
        if demo != nil {
            XCTAssertEqual(order.last, "Status footer", "\(label): Status, with its footer, is the page's last section (order \(order))")
        } else {
            XCTAssertFalse(order.contains { $0.hasPrefix("Status") }, "\(label): no Mac linked, no Status section (order \(order))")
        }
        XCTAssertEqual(order, expected, "\(label): the sections top to bottom")
        app.terminate()
    }

    /// Drags the page from its top to its bottom, a screenshot per screen, and answers the section
    /// elements in the order they show up: by the drag they first show on, then by their place on it.
    @MainActor
    private func walk(_ app: XCUIApplication, _ label: String) -> [String] {
        let window = app.windows.firstMatch
        let screen = window.frame
        var firstSeen: [String: (step: Int, y: CGFloat)] = [:]
        var last: [String: CGRect]?
        for step in 0..<30 {
            let now = settledAnchors(app, in: screen)
            for (name, frame) in now where firstSeen[name] == nil { firstSeen[name] = (step, frame.minY) }
            attach(app, "\(label)-\(step)")
            if let last, last == now { break }
            last = now
            // A held drag over the rows' left side: about 40% of the screen, no fling, no control under it.
            let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.72))
            let to = window.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.32))
            from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        }
        return firstSeen.sorted { ($0.value.step, $0.value.y) < ($1.value.step, $1.value.y) }.map(\.key)
    }

    /// The section elements on screen once two reads agree (the drag's settle ended).
    @MainActor
    private func settledAnchors(_ app: XCUIApplication, in screen: CGRect) -> [String: CGRect] {
        var previous = anchors(app, in: screen)
        for _ in 0..<10 {
            pause(0.3)
            let now = anchors(app, in: screen)
            if now == previous { return now }
            previous = now
        }
        return previous
    }

    /// Every section element on screen now, by name, from one snapshot (the topmost of a name).
    @MainActor
    private func anchors(_ app: XCUIApplication, in screen: CGRect) -> [String: CGRect] {
        guard let snapshot = try? app.snapshot() else { return [:] }
        var out: [String: CGRect] = [:]
        func visit(_ node: XCUIElementSnapshot) {
            if let name = Self.anchor(node), node.frame.height > 0, node.frame.intersects(screen),
               out[name].map({ node.frame.minY < $0.minY }) ?? true {
                out[name] = node.frame
            }
            for child in node.children { visit(child) }
        }
        visit(snapshot)
        return out
    }

    @MainActor
    private func launch(_ look: String, extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-cmux-mobile-no-restore",
                                "-cmuxMobile.setupComplete", "YES", "-cmux-mobile-tab", "settings",
                                "-cmux-mobile-settings-page", "transport",
                                "-cmuxMobile.settings.appearance", look,
                                // The v1 picker: Built-in and Tailscale only (UnfinishedFeature.webrtcTransport).
                                "-devswitch.features.webrtcTransport", "off"]
        app.launchArguments += extra
        app.launch()
        app.passFirstRunSetup()
        return app
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        let wait = XCTestExpectation(description: "settle")
        wait.isInverted = true
        _ = XCTWaiter.wait(for: [wait], timeout: seconds)
    }

    @MainActor private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}
