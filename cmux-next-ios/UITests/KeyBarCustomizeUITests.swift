import UIKit
import Vision
import XCTest

/// Aziz, 2026-12-03: a key at the right end of the key row, outside its
/// scroller, opens key row customization: reorder, add and remove keys from a
/// catalog, custom keys that type text or send keystrokes, reset to default,
/// kept on this phone.
///
/// Walks it in dark and light: the row with the Customize Keys key pinned at
/// its trailing end; the sheet; removing Paste; dragging Shift above Control;
/// adding F5 and ^R from the catalog; a custom key (the editor first refuses
/// keystrokes it can't read, then saves one that types text); the row after
/// Done; the row after a relaunch (kept); the custom key typing its text into
/// the terminal; then Reset to Default. Every state attaches a screenshot.
final class KeyBarCustomizeUITests: XCTestCase {
    private static let typed = "echo deployed"

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testCustomizeKeysDark() throws {
        try walk(look: "dark", appearance: .dark)
    }

    @MainActor
    func testCustomizeKeysLight() throws {
        try walk(look: "light", appearance: .light)
    }

    @MainActor
    private func launch(reset: Bool) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        if reset { app.launchArguments.append("-cmux-mobile-keybar-reset") }
        app.launchArguments += ZeroArm.arguments
        app.launch()
        return app
    }

    @MainActor
    private func walk(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        var app = launch(reset: true)

        // The key sits at the row's trailing end, outside the scroller.
        let customize = app.buttons["terminal.key.customize"]
        guard customize.waitForExistence(timeout: 30) else {
            return XCTFail("\(look): no Customize Keys key\n\(app.debugDescription)")
        }
        Thread.sleep(forTimeInterval: 1.5)
        let window = app.windows.firstMatch.frame
        let composer = app.buttons["terminal.key.composer"].frame
        XCTAssertEqual(customize.frame.midY, composer.midY, accuracy: 1, "\(look): on the key row's line")
        XCTAssertGreaterThan(customize.frame.maxX, window.maxX - 24, "\(look): at the row's trailing end")
        XCTAssertEqual(customize.frame.height, composer.height, accuracy: 0.5, "\(look): a key's height")
        shoot(app, "\(look)-01-row-default")
        shootRow(app, around: customize.frame, "\(look)-01-row-default-crop")

        customize.tap()
        let done = app.buttons["keyBar.customize.done"]
        guard done.waitForExistence(timeout: 10) else {
            return XCTFail("\(look): the sheet did not open\n\(app.debugDescription)")
        }
        Thread.sleep(forTimeInterval: 0.8)
        // Reset is the list's last row (below the fold on a 6.3-inch phone): scrolled to, then
        // back up to the keys.
        XCTAssertFalse(scrollTo(app, app.buttons["keyBar.customize.reset"]).isEnabled, "\(look): the default row has nothing to reset")
        _ = scrollTo(app, app.descendants(matching: .any)["keyBar.customize.row.paste"], upFirst: false)
        shoot(app, "\(look)-02-sheet")

        // Remove Paste.
        try delete(app, row: "paste", look: look)
        shoot(app, "\(look)-03-paste-removed")

        // Drag Shift above Control.
        try reorder(app, move: "shift", above: "control", look: look)
        shoot(app, "\(look)-04-shift-moved")

        // Add F5 and ^R from the catalog.
        addFromCatalog(app, "f5", look: look)
        addFromCatalog(app, "ctrl-r", look: look)
        shoot(app, "\(look)-05-catalog-added")

        // A custom key: keystrokes it can't read first, then text to type.
        scrollTo(app, app.buttons["keyBar.customize.newCustom"]).tap()
        let title = app.textFields["keyBar.custom.title"]
        guard title.waitForExistence(timeout: 5) else {
            return XCTFail("\(look): the custom key editor did not open\n\(app.debugDescription)")
        }
        title.tap()
        title.typeText("deploy")
        app.segmentedControls["keyBar.custom.kind"].buttons.element(boundBy: 1).tap()
        let value = valueField(app)
        value.tap()
        value.typeText("ctrl+banana")
        XCTAssertTrue(app.staticTexts["keyBar.custom.problem"].waitForExistence(timeout: 3), "\(look): unreadable keystrokes say why")
        XCTAssertFalse(app.buttons["keyBar.custom.save"].isEnabled, "\(look): Save waits for keystrokes it can read")
        shoot(app, "\(look)-06-custom-invalid")
        app.segmentedControls["keyBar.custom.kind"].buttons.element(boundBy: 0).tap()
        let field = valueField(app)
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 14) + Self.typed)
        XCTAssertTrue(app.buttons["keyBar.custom.save"].isEnabled, "\(look): a text key with a label saves")
        shoot(app, "\(look)-07-custom-editor")
        app.buttons["keyBar.custom.save"].tap()
        XCTAssertTrue(done.waitForExistence(timeout: 5))
        Thread.sleep(forTimeInterval: 1)
        let customRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'keyBar.customize.row.custom-'")).firstMatch
        XCTAssertTrue(scrollTo(app, customRow, upFirst: false).exists, "\(look): the custom key is in the row's list")
        shoot(app, "\(look)-08-sheet-customized")
        XCTAssertTrue(scrollTo(app, app.buttons["keyBar.customize.reset"]).isEnabled, "\(look): a changed row can be reset")
        done.tap()

        // The row: no Paste, Shift before Control.
        XCTAssertTrue(waitGone(app.descendants(matching: .any)["terminal.key.paste"]), "\(look): Paste left the row")
        Thread.sleep(forTimeInterval: 1)
        checkReordered(app, look: look, when: "after Done")
        shoot(app, "\(look)-09-row-customized")
        shootRow(app, around: customize.frame, "\(look)-09-row-customized-crop")

        // Kept on this phone: a relaunch keeps the row.
        app.terminate()
        app = launch(reset: false)
        guard app.buttons["terminal.key.customize"].waitForExistence(timeout: 30) else {
            return XCTFail("\(look): no key row after the relaunch\n\(app.debugDescription)")
        }
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(app.descendants(matching: .any)["terminal.key.paste"].exists, "\(look): Paste stays out after a relaunch")
        checkReordered(app, look: look, when: "after a relaunch")
        shoot(app, "\(look)-10-row-after-relaunch")

        // The row's end: F5, ^R and the custom key; the custom key types its text.
        scrollRowToEnd(app)
        shoot(app, "\(look)-11-row-end")
        shootRow(app, around: app.buttons["terminal.key.customize"].frame, "\(look)-11-row-end-crop")
        XCTAssertTrue(app.buttons["terminal.key.f5"].exists, "\(look): F5 is in the row\n\(app.debugDescription)")
        XCTAssertTrue(app.buttons["terminal.key.ctrl-r"].exists, "\(look): ^R is in the row")
        let customKey = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'terminal.key.custom-'")).firstMatch
        if customKey.exists {
            XCTAssertEqual(customKey.label, "deploy", "\(look): the custom key's label")
            customKey.tap()
            Thread.sleep(forTimeInterval: 2)
            let typed = app.screenshot()
            shoot(typed, "\(look)-12-custom-key-typed")
            let lines = try Self.text(in: typed.image)
            attach(lines.joined(separator: "\n"), "\(look)-12-screen-text")
            XCTAssertTrue(lines.contains { $0.lowercased().contains(Self.typed) },
                          "\(look): the custom key typed “\(Self.typed)”; on screen: \(lines)")
        } else {
            XCTFail("\(look): the custom key is not in the row\n\(app.debugDescription)")
        }

        // Reset to Default.
        app.buttons["terminal.key.customize"].tap()
        XCTAssertTrue(app.buttons["keyBar.customize.done"].waitForExistence(timeout: 10))
        scrollTo(app, app.buttons["keyBar.customize.reset"]).tap()
        let confirm = resetConfirmation(app)
        XCTAssertTrue(confirm.exists, "\(look): Reset asks first\n\(app.debugDescription)")
        shoot(app, "\(look)-13-reset-confirm")
        confirm.tap()
        let pasteRow = app.descendants(matching: .any)["keyBar.customize.row.paste"]
        XCTAssertTrue(scrollTo(app, pasteRow, upFirst: false).exists, "\(look): Paste is back in the list")
        shoot(app, "\(look)-14-sheet-reset")
        app.buttons["keyBar.customize.done"].tap()
        Thread.sleep(forTimeInterval: 1)
        scrollRowToStart(app)
        XCTAssertTrue(app.descendants(matching: .any)["terminal.key.paste"].waitForExistence(timeout: 5), "\(look): the default row is back")
        let control = app.buttons["terminal.key.control"]
        let shift = app.buttons["terminal.key.shift"]
        XCTAssertTrue(control.exists && shift.exists, "\(look): Control and Shift are in the row\n\(app.debugDescription)")
        XCTAssertLessThan(control.frame.maxX, shift.frame.minX + 0.5, "\(look): Control leads again after the reset")
        shoot(app, "\(look)-15-row-reset")
        app.terminate()
    }

    // MARK: Steps

    /// Removes a row from the sheet's list: swipe, then Delete (edit mode's
    /// ⊖ then Delete when the swipe does not offer it).
    @MainActor
    private func delete(_ app: XCUIApplication, row id: String, look: String) throws {
        let row = app.descendants(matching: .any)["keyBar.customize.row.\(id)"]
        guard row.waitForExistence(timeout: 5) else {
            return XCTFail("\(look): no \(id) row\n\(app.debugDescription)")
        }
        let cell = app.cells.containing(.any, identifier: "keyBar.customize.row.\(id)").firstMatch
        let middle = app.windows.firstMatch.frame.midX
        // Edit mode shows ⊖ at the row's leading edge; it (or a swipe) reveals
        // the trailing Delete. Tap the trailing one when it shows, else ⊖.
        for attempt in 0..<4 where row.exists {
            let deletes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Delete'")).allElementsBoundByIndex
                .filter { $0.exists && $0.isHittable }
            if let trailing = deletes.first(where: { $0.frame.minX > middle }) {
                trailing.tap()
            } else if let leading = deletes.first(where: { $0.frame.midY >= cell.frame.minY && $0.frame.midY <= cell.frame.maxY }) {
                leading.tap()
            } else if attempt == 0 {
                cell.swipeLeft()
            }
            _ = waitGone(row, timeout: 1.5)
        }
        XCTAssertFalse(row.exists, "\(look): \(id) removed from the list\n\(app.debugDescription)")
    }

    /// Drags a row's reorder handle onto another row's.
    @MainActor
    private func reorder(_ app: XCUIApplication, move id: String, above target: String, look: String) throws {
        let cell = app.cells.containing(.any, identifier: "keyBar.customize.row.\(id)").firstMatch
        let targetCell = app.cells.containing(.any, identifier: "keyBar.customize.row.\(target)").firstMatch
        guard cell.waitForExistence(timeout: 5), targetCell.exists else {
            return XCTFail("\(look): no \(id) or \(target) row\n\(app.debugDescription)")
        }
        let handle = cell.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Reorder'")).firstMatch
        let start = handle.exists
            ? handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            : cell.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5))
        let end = targetCell.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.2))
        start.press(forDuration: 0.6, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertLessThan(cell.frame.minY, targetCell.frame.minY, "\(look): \(id) moved above \(target)\n\(app.debugDescription)")
    }

    @MainActor
    private func checkReordered(_ app: XCUIApplication, look: String, when: String) {
        let control = app.buttons["terminal.key.control"]
        let shift = app.buttons["terminal.key.shift"]
        XCTAssertTrue(control.exists && shift.exists, "\(look): Control and Shift are in the row \(when)\n\(app.debugDescription)")
        XCTAssertLessThan(shift.frame.maxX, control.frame.minX + 0.5, "\(look): Shift leads Control in the row \(when)")
    }

    @MainActor
    private func addFromCatalog(_ app: XCUIApplication, _ id: String, look: String) {
        let add = scrollTo(app, app.buttons["keyBar.customize.add.\(id)"])
        guard add.exists else {
            return XCTFail("\(look): the catalog has no \(id)\n\(app.debugDescription)")
        }
        add.tap()
        XCTAssertTrue(waitGone(app.buttons["keyBar.customize.add.\(id)"]), "\(look): \(id) left the catalog")
        let row = app.descendants(matching: .any)["keyBar.customize.row.\(id)"]
        XCTAssertTrue(scrollTo(app, row, upFirst: false).exists, "\(look): \(id) is in the row's list")
    }

    @MainActor
    private func valueField(_ app: XCUIApplication) -> XCUIElement {
        let field = app.textFields["keyBar.custom.value"]
        return field.exists ? field : app.textViews["keyBar.custom.value"]
    }

    @MainActor
    private func resetConfirmation(_ app: XCUIApplication) -> XCUIElement {
        let byID = app.buttons["keyBar.customize.reset.confirm"]
        if byID.waitForExistence(timeout: 3) { return byID }
        return app.buttons.matching(NSPredicate(format: "label == 'Reset to Default' AND identifier != 'keyBar.customize.reset'")).firstMatch
    }

    /// Swipes the sheet's list until `element` is hittable.
    @discardableResult @MainActor
    private func scrollTo(_ app: XCUIApplication, _ element: XCUIElement, upFirst: Bool = true) -> XCUIElement {
        let list = app.collectionViews.firstMatch.exists ? app.collectionViews.firstMatch : app.tables.firstMatch
        let passes: [Bool] = upFirst ? [true, false] : [false, true]
        for up in passes {
            for _ in 0..<30 where !(element.exists && element.isHittable) {
                if up { list.swipeUp(velocity: .slow) } else { list.swipeDown(velocity: .slow) }
            }
        }
        return element
    }

    /// Drags the key row to its end.
    @MainActor
    private func scrollRowToEnd(_ app: XCUIApplication) {
        dragRow(app, from: 0.8, to: 0.45)
    }

    /// Drags the key row back to its start.
    @MainActor
    private func scrollRowToStart(_ app: XCUIApplication) {
        dragRow(app, from: 0.45, to: 0.8)
    }

    @MainActor
    private func dragRow(_ app: XCUIApplication, from: CGFloat, to: CGFloat) {
        let row = app.buttons["terminal.key.customize"].frame
        let window = app.windows.firstMatch.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        for _ in 0..<8 {
            let start = origin.withOffset(CGVector(dx: window.width * from, dy: row.midY))
            let end = origin.withOffset(CGVector(dx: window.width * to, dy: row.midY))
            start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .fast, thenHoldForDuration: 0)
        }
        Thread.sleep(forTimeInterval: 1.5)
    }

    private func waitGone(_ element: XCUIElement, timeout: TimeInterval = 5) -> Bool {
        XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)],
                         timeout: timeout) == .completed
    }

    // MARK: Evidence

    @MainActor
    private func shoot(_ app: XCUIApplication, _ name: String) {
        shoot(app.screenshot(), name)
    }

    private func shoot(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// The key row's band, the screen's full width.
    @MainActor
    private func shootRow(_ app: XCUIApplication, around key: CGRect, _ name: String) {
        let shot = app.screenshot()
        let window = app.windows.firstMatch.frame
        let band = CGRect(x: 0, y: key.minY - 12, width: window.width, height: key.height + 24)
        guard let cg = shot.image.cgImage else { return }
        let scale = CGFloat(cg.width) / shot.image.size.width
        let pixels = CGRect(x: band.minX * scale, y: band.minY * scale, width: band.width * scale, height: band.height * scale).integral
        guard let crop = cg.cropping(to: pixels) else { return }
        let attachment = XCTAttachment(image: UIImage(cgImage: crop, scale: shot.image.scale, orientation: .up))
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func attach(_ text: String, _ name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Text on screen, one string per line Vision reads.
    private static func text(in image: UIImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: try XCTUnwrap(image.cgImage)).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    }
}
