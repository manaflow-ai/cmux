import XCTest

/// T130 experiment (not for merge): the image report's scroll, measured in the app by
/// BrowserScrollFrameProbe, in a plain web view and in the tab with pieces turned off.
final class BrowserScrollExperimentUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor
    func testScrollVariants() {
        let variants: [(name: String, kind: String, off: String)] = [
            ("bare", "imagereport-bare", ""),
            ("tab", "imagereport", ""),
            ("tab-nokvo", "imagereport", "kvo"),
            ("tab-noedge", "imagereport", "edge"),
            ("tab-nomirror", "imagereport", "mirror"),
            ("tab-noall", "imagereport", "kvo,edge,mirror,held"),
            ("tab-again", "imagereport", ""),
            ("bare-again", "imagereport-bare", ""),
        ]
        var report = "variant frames moving_ms hitches hitch_ms hitch_ms_per_s busy_ms_per_frame worst_ms\n"
        for variant in variants {
            let app = XCUIApplication()
            app.launchArguments += ["-cmux-mobile-browser-placement", variant.kind, "-cmuxMobile.settings.browserOpenDefault", "phone",
                                    "-cmux-mobile-gallery-appearance", "dark", "-cmuxMobile.settings.appearance", "dark"]
            if !variant.off.isEmpty { app.launchArguments += ["-cmux-t130-off", variant.off] }
            app.launch()
            let web = app.webViews.firstMatch
            guard web.waitForExistence(timeout: 30), web.staticTexts["Mac app icon"].waitForExistence(timeout: 60) else {
                report += "\(variant.name) did not load\n"
                app.terminate()
                continue
            }
            for _ in 0..<3 { fling(app, up: true) }
            for _ in 0..<3 { fling(app, up: false) }
            let before = probe(app)
            for _ in 0..<6 { fling(app, up: true) }
            for _ in 0..<6 { fling(app, up: false) }
            let after = probe(app)
            let d = after.mapValues { $0 } .merging(before) { a, b in a - b }
            let frames = d["frames"] ?? 0, moving = d["moving_ms"] ?? 0, hitchMs = d["hitch_ms"] ?? 0
            report += String(format: "%@ %.0f %.0f %.0f %.1f %.1f %.2f %.1f watching=%@\n", variant.name, frames, moving, d["hitches"] ?? 0, hitchMs,
                             moving > 0 ? hitchMs * 1000 / moving : 0, frames > 0 ? (d["busy_ms"] ?? 0) / frames : 0, after["worst_ms"] ?? 0,
                             (app.descendants(matching: .any)["browser.scrollProbe"].value as? String ?? "").contains("watching=yes") ? "yes" : "no")
            app.terminate()
        }
        let attachment = XCTAttachment(string: report)
        attachment.name = "scroll-variants"
        attachment.lifetime = .keepAlways
        add(attachment)
        print("T130REPORT\n\(report)")
    }

    /// One quick fling in the page's middle, away from the bars, then its deceleration.
    @MainActor private func fling(_ app: XCUIApplication, up: Bool) {
        let low = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        let high = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32))
        (up ? low : high).press(forDuration: 0.02, thenDragTo: up ? high : low, withVelocity: .fast, thenHoldForDuration: 0)
        RunLoop.current.run(until: Date().addingTimeInterval(1.6))
    }

    @MainActor private func probe(_ app: XCUIApplication) -> [String: Double] {
        let value = app.descendants(matching: .any)["browser.scrollProbe"].value as? String ?? ""
        var out: [String: Double] = [:]
        for pair in value.split(separator: " ") {
            let parts = pair.split(separator: "=")
            if parts.count == 2, let number = Double(parts[1]) { out[String(parts[0])] = number }
        }
        return out
    }
}
