import Foundation
import XCTest

/// One app under the harness's hands, with the few moves the recipes are written in. Every move
/// throws a `StepError` that says what was missing, so a state that cannot be reached is recorded
/// with its reason instead of failing the whole walk.
struct Walker {
    let app: XCUIApplication
    let config: RunConfig
    var isRef: Bool { config.side == "ref" }

    // MARK: Finding

    func any(id: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    func any(idPrefix prefix: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH %@", prefix))
    }

    func any(label: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    func any(labelContains text: String) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    // MARK: Moves

    @discardableResult
    func wait(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 15) throws -> XCUIElement {
        guard element.waitForExistence(timeout: timeout) else { throw StepError("did not appear in \(Int(timeout)) s: \(what)") }
        return element
    }

    func waitGone(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 10) throws {
        guard element.waitForNonExistence(timeout: timeout) else { throw StepError("still on screen after \(Int(timeout)) s: \(what)") }
    }

    func tap(_ element: XCUIElement, _ what: String, timeout: TimeInterval = 15) throws {
        try wait(element, what, timeout: timeout)
        if element.isHittable { element.tap() } else { element.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
    }

    func longPress(_ element: XCUIElement, _ what: String, seconds: TimeInterval = 1.0) throws {
        try wait(element, what)
        element.press(forDuration: seconds)
    }

    /// A slow leftward drag on a row that stops with the row's actions open (no full swipe).
    func swipeRowOpen(_ element: XCUIElement, _ what: String) throws {
        try wait(element, what)
        let from = element.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        let to = element.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5))
        from.press(forDuration: 0.1, thenDragTo: to, withVelocity: 400, thenHoldForDuration: 0.3)
    }

    /// Drag from the screen's left edge to the right: the system's back gesture.
    func swipeBack() {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: to)
    }

    /// Drag the page's content down by `points` and hold (pull-down search, pull to refresh).
    func dragDown(points: CGFloat, fromY: CGFloat = 0.35, hold: TimeInterval = 0.2) {
        let window = app.windows.firstMatch
        let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: fromY))
        let to = from.withOffset(CGVector(dx: 0, dy: points))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: 600, thenHoldForDuration: hold)
    }

    func pause(_ seconds: TimeInterval) { Thread.sleep(forTimeInterval: seconds) }

    /// The first of `candidates` that shows up within `timeout`; throws when none does.
    func first(of candidates: [XCUIElement], _ what: String, timeout: TimeInterval = 15) throws -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            for element in candidates where element.exists { return element }
            Thread.sleep(forTimeInterval: 0.2)
        } while Date() < deadline
        throw StepError("did not appear in \(Int(timeout)) s: \(what)")
    }

    /// The software keyboard, after `field` is tapped (a field that already has focus is left alone).
    func keyboard(on field: XCUIElement, _ what: String) throws {
        if !app.keyboards.firstMatch.exists {
            try tap(field, what)
        }
        guard app.keyboards.firstMatch.waitForExistence(timeout: 8) else {
            throw StepError("the keyboard did not come up after a tap on \(what)")
        }
    }

    func type(_ text: String) { app.typeText(text) }

    /// The pull-down search field of a root list: pulled out from under the navigation bar when it
    /// is tucked away, then focused.
    func openSearch() throws {
        let field = app.searchFields.firstMatch
        for _ in 0..<3 where !(field.exists && field.isHittable) {
            dragDown(points: 160, fromY: 0.3, hold: 0.1)
            pause(0.6)
        }
        guard field.exists else { throw StepError("no search field after three pulls on the list") }
        try keyboard(on: field, "the search field")
    }

    /// Scroll the page up by dragging (a drag, not a flick: the list stops where the finger does).
    func scrollUp(points: CGFloat) {
        let window = app.windows.firstMatch
        let from = window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        from.press(forDuration: 0.05, thenDragTo: from.withOffset(CGVector(dx: 0, dy: -points)), withVelocity: 500, thenHoldForDuration: 0.3)
    }

    /// Scroll up until `element` can be tapped (at most `tries` drags).
    func bringUp(_ element: XCUIElement, _ what: String, tries: Int = 8) throws {
        for _ in 0..<tries {
            if element.exists && element.isHittable { return }
            scrollUp(points: 300)
            pause(0.4)
        }
        guard element.exists && element.isHittable else { throw StepError("not reachable by scrolling: \(what)") }
    }

    /// Scroll to the very end of the page.
    func scrollToEnd(tries: Int = 8) {
        var last = Data()
        for _ in 0..<tries {
            scrollUp(points: 500)
            pause(0.5)
            let now = XCUIScreen.main.screenshot().pngRepresentation
            if now == last { return }
            last = now
        }
    }
}
