import UIKit
import XCTest

/// Aziz, 2026-12-09, on his phone's Chief tab at launch ("Approve this iPhone on <tagged dev Mac>",
/// "Look for cmux on your Mac", a spinner): "When i first launch the app i sometimes get
/// this loading state saying i still need approval (it disappears after a few secs)." His phone was
/// paired long before. The Mac app had just started: its stored list did not count yet, so hostd held
/// the phone and its app let it back in by itself a few seconds later. hostd said `pending` for that
/// hold, and the phone read any `pending` as "the person is asked".
///
/// Scenes (DemoDriver+PairingLaunch.swift): the phone's own pairing code answers hostd's frames at
/// their times. Each test saves a frame every half second through the first seconds; on the tree
/// before the fix the reconnect frames show "Approve this iPhone".
final class PairingLaunchBannerUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testReconnectingPairedPhoneNeverSaysApproveLight() throws { try reconnect(dark: false) }
    @MainActor func testReconnectingPairedPhoneNeverSaysApproveDark() throws { try reconnect(dark: true) }
    @MainActor func testPhoneTheMacAsksAboutSaysApproveLight() throws { try asked("pairing-asked", dark: false) }
    @MainActor func testPhoneTheMacAsksAboutSaysApproveDark() throws { try asked("pairing-asked", dark: true) }
    @MainActor func testRemovedPhoneAskingAgainSaysApproveDark() throws { try asked("pairing-revoked", dark: true) }
    @MainActor func testOlderMacPendingStillSaysApproveLight() throws { try asked("pairing-older-mac", dark: false) }

    /// Held for 4 s, then in: no frame says "Approve this iPhone", and Chief's tab is there throughout.
    @MainActor private func reconnect(dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = launch("pairing-reconnect", dark: dark)
        defer { app.terminate() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 40), "\(look): the app is up")
        var flashed: [Int] = []
        // The scene starts 1.2 s after launch and holds 4.2 s: 16 frames cover it with room after.
        for frame in 0..<16 {
            shot(app, "pairing-reconnect-\(look)-\(String(format: "%02d", frame))")
            if approve(app).exists { flashed.append(frame) }
            pause(0.5)
        }
        XCTAssertEqual(flashed, [], "\(look): a paired phone that reconnects said \"Approve this \(app.expectedDeviceName)\" in frames \(flashed)")
        XCTAssertFalse(approve(app).exists, "\(look): nothing to approve once in")
    }

    /// A Mac that asks its person: "Approve this iPhone on Mac Studio" shows and stays.
    @MainActor private func asked(_ scene: String, dark: Bool) throws {
        let look = dark ? "dark" : "light"
        let app = launch(scene, dark: dark)
        defer { app.terminate() }
        for frame in 0..<4 {
            shot(app, "\(scene)-\(look)-\(String(format: "%02d", frame))")
            pause(0.5)
        }
        let banner = approve(app)
        XCTAssertTrue(banner.waitForExistence(timeout: 20), "\(look): \(scene) says \"Approve this \(app.expectedDeviceName)\"\n\(app.debugDescription)")
        pause(0.8) // the banner slides in
        shot(app, "\(scene)-\(look)-asked")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Look for cmux on your Mac"))
                          .firstMatch.exists, "\(look): it says where to look")
        pause(2)
        XCTAssertTrue(approve(app).exists, "\(look): it stays while the Mac asks")
        shot(app, "\(scene)-\(look)-still-asked")
    }

    @MainActor private func approve(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Approve this \(app.expectedDeviceName)")).firstMatch
    }

    @MainActor private func launch(_ demo: String, dark: Bool) -> XCUIApplication {
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-no-restore",
                                "-cmuxMobile.settings.appearance", dark ? "dark" : "light",
                                "-cmux-mobile-demo", demo]
        app.launch()
        return app
    }

    @MainActor private func shot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "settle")], timeout: seconds) // test: paces the frames
    }
}
