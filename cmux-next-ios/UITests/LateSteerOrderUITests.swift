import XCTest

final class LateSteerOrderUITests: XCTestCase {
    @MainActor
    func testLateSteerOrder() {
        let scenarios = [("user-late-steer-running", false), ("user-late-steer-ended", true), ("user-steer-work-after", false)]
        for look in ["light", "dark"] {
            for (scenario, steerFirst) in scenarios {
                let app = XCUIApplication()
                app.launchArguments = ["-cmux-mobile-agent-chat-gallery", scenario, "-cmux-mobile-gallery-appearance", look]
                app.launch()
                defer { app.terminate() }

                let steer = app.staticTexts["Also check the header."].firstMatch
                let reply = app.staticTexts["The grid now fits the window."].firstMatch
                guard steer.waitForExistence(timeout: 30), reply.waitForExistence(timeout: 10) else {
                    XCTFail("The steer and reply should both be visible in \(scenario) (\(look))")
                    continue
                }
                let attachment = XCTAttachment(screenshot: app.screenshot())
                attachment.name = "chatgallery__\(scenario)__default__\(look)"
                attachment.lifetime = .keepAlways
                add(attachment)

                if steerFirst {
                    let work = app.descendants(matching: .any)
                        .matching(NSPredicate(format: "label BEGINSWITH %@", "Worked for")).firstMatch
                    XCTAssertTrue(work.exists)
                    XCTAssertLessThan(work.frame.midY, steer.frame.midY)
                    XCTAssertLessThan(steer.frame.midY, reply.frame.midY)
                } else {
                    XCTAssertLessThan(reply.frame.midY, steer.frame.midY)
                }
            }
        }
    }
}
