import XCTest

/// The Chief widget mocks (plans/cmux-next/chief-widgets-DESIGN.md): every variant of the top twelve use
/// cases of the DEBUG gallery (`ChiefWidgetsGalleryRoot`, CmuxMobileChief), each in its own launch,
/// light and dark. Screens only; it asserts no taste. Attachments are named
/// `chiefwidgets__<id>__v<variant>__<appearance>`.
///
/// Environment (TEST_RUNNER_ prefix through xcodebuild): `CMUX_CHIEF_WIDGETS_ONLY=a,b` limits the use
/// cases, `CMUX_CHIEF_WIDGETS_LOOKS=light,dark` the looks.
final class ChiefWidgetsGalleryUITests: XCTestCase {
    /// The top twelve and their variant counts, as ChiefWidgetCatalog ranks them (`phoneCount`).
    static let cases: [(id: String, variants: Int)] = [
        ("subagent-report", 2), ("decision", 3), ("merge-hold", 3), ("agent-progress", 2), ("agent-stopped", 2), ("approve", 2),
        ("needs-you", 2), ("ci-run", 1), ("money-pick", 2), ("review-findings", 2), ("dev-build", 2), ("before-after", 1),
    ]

    override func setUp() {
        continueAfterFailure = true
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor
    func testLight() { capture(looks: ["light"]) }

    @MainActor
    func testDark() { capture(looks: ["dark"]) }

    @MainActor
    private func capture(looks: [String]) {
        let env = ProcessInfo.processInfo.environment
        let only = env["CMUX_CHIEF_WIDGETS_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }
        let wanted = env["CMUX_CHIEF_WIDGETS_LOOKS"].map { Set($0.split(separator: ",").map(String.init)) }
        for look in looks where wanted?.contains(look) ?? true {
            XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
            for (id, count) in Self.cases where only?.contains(id) ?? true {
                for variant in 1...count {
                    let app = XCUIApplication()
                    app.launchArguments = ["-cmux-mobile-chief-widgets", id, "-cmux-mobile-chief-widgets-variant", String(variant),
                                           "-cmux-mobile-gallery-appearance", look, "-cmux-mobile-no-restore"]
                    app.launch()
                    let ready = app.descendants(matching: .any)["chiefWidgets.ready.\(id).\(variant)"]
                    if !ready.waitForExistence(timeout: 30) { XCTFail("\(id) v\(variant) (\(look)) never became ready") }
                    // The glass settles after its first frames.
                    Thread.sleep(forTimeInterval: 0.8)
                    let shot = XCTAttachment(screenshot: app.screenshot())
                    shot.name = "chiefwidgets__\(id)__v\(variant)__\(look)"
                    shot.lifetime = .keepAlways
                    add(shot)
                    app.terminate()
                }
            }
        }
    }
}
