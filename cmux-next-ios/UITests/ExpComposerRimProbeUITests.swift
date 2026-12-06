import UIKit
import XCTest

/// EXPERIMENT ONLY (not for the PR): the terminal composer at 1 to 14 lines per glass variant
/// (`-cmuxExpGlass N`); full screens and the field's frame, read offline.
final class ExpComposerRimProbeUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    @MainActor func testV0() throws { try run(0, looks: [("dark", .dark), ("light", .light)]) }
    @MainActor func testV1() throws { try run(1, looks: [("dark", .dark)]) }
    @MainActor func testV2() throws { try run(2, looks: [("dark", .dark)]) }
    @MainActor func testV4() throws { try run(4, looks: [("dark", .dark)]) }
    @MainActor func testV6() throws { try run(6, looks: [("dark", .dark)]) }
    @MainActor func testV7() throws { try run(7, looks: [("dark", .dark)]) }
    @MainActor func testV8() throws { try run(8, looks: [("dark", .dark)]) }
    @MainActor func testV9() throws { try run(9, looks: [("dark", .dark)]) }
    @MainActor func testV11() throws { try run(11, looks: [("dark", .dark)]) }
    @MainActor func testV12() throws { try run(12, looks: [("dark", .dark)]) }
    @MainActor func testV13() throws { try run(13, looks: [("dark", .dark)]) }
    @MainActor func testV20() throws { try run(20, looks: [("dark", .dark)]) }
    @MainActor func testV50() throws { try run(50, looks: [("dark", .dark)]) }
    @MainActor func testV60() throws { dumpMode = true; try run(60, looks: [("dark", .dark), ("light", .light)]) }
    @MainActor func testChain() throws { dumpMode = true; chainMode = true; try run(0, looks: [("dark", .dark)]) }
    @MainActor func testV70() throws { dumpMode = true; chainMode = true; try run(70, looks: [("dark", .dark)]) }
    @MainActor func testV71() throws { dumpMode = true; chainMode = true; try run(71, looks: [("dark", .dark)]) }
    @MainActor func testV72() throws { dumpMode = true; chainMode = true; try run(72, looks: [("dark", .dark)]) }
    private var chainMode = false
    @MainActor func testDump() throws { dumpMode = true; try run(0, looks: [("dark", .dark)]) }

    private var dumpMode = false
    @MainActor func testV21() throws { try run(21, looks: [("dark", .dark)]) }

    private var lines: [String] = []

    @MainActor
    private func run(_ variant: Int, looks: [(String, XCUIDevice.Appearance)]) throws {
        for (look, appearance) in looks {
            XCUIDevice.shared.appearance = appearance
            try walk(variant: variant, look: look)
        }
        XCUIDevice.shared.appearance = .dark
        let note = XCTAttachment(string: lines.joined(separator: "\n"))
        note.name = "v\(variant)-frames"
        note.lifetime = .keepAlways
        add(note)
    }

    @MainActor
    private func walk(variant: Int, look: String) throws {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle",
                                "-cmuxExpGlass", String(variant)] + (dumpMode ? ["-cmuxExpDump", "1"] : []) + (chainMode ? ["-cmuxExpChain", "1"] : [])
        _ = look
        app.launch()
        defer { app.terminate() }
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30))
        Thread.sleep(forTimeInterval: 2)
        // A draft kept from an earlier launch goes with a send.
        if let value = field.value as? String, !value.isEmpty, field.frame.height > 45 {
            app.buttons["terminal.composer.send"].firstMatch.tap()
            Thread.sleep(forTimeInterval: 1.5)
        }
        snap(app, "v\(variant)-\(look)-empty-kbddown")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        field.typeText("line 1")
        Thread.sleep(forTimeInterval: 1.2)
        snap(app, "v\(variant)-\(look)-l01-kbdup")
        for count in 2...14 {
            if count == 4, chainMode {
                let rows = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                rows.press(forDuration: 0.05, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
                Thread.sleep(forTimeInterval: 1.5)
                snap(app, "v\(variant)-\(look)-l03-rowsup")
            }
            field.typeText("\nline \(count)")
            if [2, 3, 4, 5, 6, 8, 10, 14].contains(count) {
                Thread.sleep(forTimeInterval: 1.2)
                snap(app, String(format: "v%d-%@-l%02d-kbdup", variant, look, count))
            }
        }
        field.typeText("\nline 15\nline 16")
        Thread.sleep(forTimeInterval: 1.2)
        snap(app, "v\(variant)-\(look)-l16-kbdup")
        field.swipeDown(velocity: .slow)
        Thread.sleep(forTimeInterval: 2)
        snap(app, "v\(variant)-\(look)-l16-scrolled")
        for _ in 0..<3 where app.keyboards.firstMatch.exists {
            app.descendants(matching: .any)["terminal.key.keyboard"].firstMatch.tap()
            _ = app.keyboards.firstMatch.waitForNonExistence(timeout: 3)
        }
        Thread.sleep(forTimeInterval: 1.5)
        snap(app, "v\(variant)-\(look)-l16-kbddown")
        // Leave no draft for the next launch.
        app.buttons["terminal.composer.send"].firstMatch.tap()
        Thread.sleep(forTimeInterval: 1)
    }

    @MainActor
    private func snap(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
        let field = app.textViews["terminal.composer.field"].firstMatch
        let send = app.buttons["terminal.composer.send"].firstMatch
        let attach = app.buttons["terminal.composer.attach"].firstMatch
        if dumpMode {
            let probe = app.descendants(matching: .any)["exp.glassdump"].firstMatch
            Thread.sleep(forTimeInterval: 1.2)
            let note = XCTAttachment(string: (probe.value as? String) ?? "(no dump)")
            note.name = "dump-\(name)"
            note.lifetime = .keepAlways
            add(note)
        }
        lines.append("\(name) field=\(field.frame) send=\(send.frame) attach=\(attach.exists ? attach.frame : .zero) window=\(app.windows.firstMatch.frame)")
    }
}
