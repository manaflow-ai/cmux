import UIKit
import XCTest

/// A file preview's top right is one toolbar group: Preview, Source and More on one shared glass
/// background, no control in it that draws a glass capsule of its own.
///
/// Aziz, 2026-12-04, on his phone (dark): "looks like there is liquid glass over liquid glass in the
/// top right toolbar as you can see, which goes against HIG. make it a single toolbar group". The
/// Preview/Source switch was a segmented `Picker` in its own `ToolbarItem`. In an iOS 26 navigation
/// bar the trailing items share one glass background, and a segmented control draws its own glass
/// capsule (and its selected segment's pill), so the switch sat as a glass capsule inside the
/// group's glass, next to More.
///
/// `-cmux-mobile-demo file-preview` opens an `index.html` full screen, as a file tapped in a chat
/// opens. For Preview and for Source, at rest and with the page scrolled under the bar, light and
/// dark, it checks:
/// - the bar has no segmented control (the control that drew the second glass layer);
/// - Preview, Source and More are items of the bar in one row: the same height and middle as
///   More, left to right, each next to the one before (at most ``maxGap`` apart), inside one span
///   no wider than ``maxGroupWidth`` (no second group, no space between groups);
/// - the shown mode is the selected item, and only it.
/// Each state attaches the screen (`file-preview-<look>-<state>`), the bar cropped
/// (`file-preview-<look>-<state>-bar`) and the frames read (`...-frames`, also printed as a
/// `FILEPREVIEW` line).
///
///     scripts/ios-live/ios-live test test ui=FilePreviewToolbarUITests video
///     cmux-ci run --class simulator --script scripts/ci/cmux-next-ios-sim.sh --ref SHA \
///       --arg test --arg ui=FilePreviewToolbarUITests --arg video --artifact artifacts/ios-sim/evidence.zip
final class FilePreviewToolbarUITests: XCTestCase {
    /// Items of one group sit side by side; a gap wider than this is a space between two groups.
    static let maxGap: CGFloat = 6
    /// Three 44 pt items with their padding; a second group (and its spacer) makes it wider.
    static let maxGroupWidth: CGFloat = 170

    override func setUp() {
        continueAfterFailure = true
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        XCUIDevice.shared.appearance = .light
    }

    @MainActor func testTrailingItemsAreOneGroupLight() { trailingGroup(look: "light") }
    @MainActor func testTrailingItemsAreOneGroupDark() { trailingGroup(look: "dark") }

    @MainActor
    private func trailingGroup(look: String) {
        let app = launch(look: look)
        let bar = app.navigationBars.firstMatch
        XCTAssertTrue(app.buttons["artifact.close"].waitForExistence(timeout: 30), "the preview's Close\n\(app.debugDescription)")
        XCTAssertTrue(item(bar, "More").waitForExistence(timeout: 15), "the preview's More\n\(bar.debugDescription)")
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 15), "the rendered page\n\(app.debugDescription)")
        pause(1.0)
        check(app, bar, look: look, state: "preview", shown: "Preview")

        scroll(app, look: look)
        check(app, bar, look: look, state: "preview-scrolled", shown: "Preview")

        tapMode(bar, "Source", segment: 1)
        XCTAssertTrue(waitFor(10) { app.webViews.count == 0 }, "Source replaces the rendered page\n\(app.debugDescription)")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "<!doctype html>")).firstMatch
            .waitForExistence(timeout: 10), "Source shows the file's text\n\(app.debugDescription)")
        pause(1.0)
        check(app, bar, look: look, state: "source", shown: "Source")

        scroll(app, look: look)
        check(app, bar, look: look, state: "source-scrolled", shown: "Source")

        // Tapping the shown mode keeps it; tapping the other switches back.
        tapMode(bar, "Source", segment: 1)
        pause(0.6)
        XCTAssertTrue(selected(item(bar, "Source")), "\(look): Source stays shown after a tap on it")
        tapMode(bar, "Preview", segment: 0)
        XCTAssertTrue(app.webViews.firstMatch.waitForExistence(timeout: 10), "Preview brings the rendered page back")
        pause(0.8)
        XCTAssertTrue(selected(item(bar, "Preview")), "\(look): Preview is shown again")
        XCTAssertFalse(selected(item(bar, "Source")), "\(look): Source is not")
        app.terminate()
    }

    // MARK: The check

    @MainActor
    private func check(_ app: XCUIApplication, _ bar: XCUIElement, look: String, state: String, shown: String) {
        let name = "file-preview-\(look)-\(state)"
        let shot = XCUIScreen.main.screenshot()
        attach(shot.image, name)
        let names = ["Preview", "Source", "More"]
        let frames = names.map { item(bar, $0).frame }
        let segmented = bar.segmentedControls.count
        let barFrame = bar.frame
        attach(Self.crop(shot.image, to: barFrame.insetBy(dx: 0, dy: -8), screenWidth: app.frame.width), "\(name)-bar")
        let selection = names.map { "\($0)=\(selected(item(bar, $0)) ? "on" : "off")" }.joined(separator: " ")
        let line = "FILEPREVIEW \(name) bar=\(barFrame) segmented=\(segmented) "
            + zip(names, frames).map { "\($0)=\($1)" }.joined(separator: " ") + " \(selection)"
        print(line)
        attachText(line + "\n\n" + bar.debugDescription, "\(name)-frames")

        XCTAssertEqual(segmented, 0, "\(name): the bar holds a segmented control, which draws its own glass capsule inside the group's glass")
        guard frames.allSatisfy({ !$0.isEmpty }) else {
            return XCTFail("\(name): Preview, Source and More are not all in the bar: \(line)")
        }
        let more = frames[2]
        for (label, frame) in zip(names, frames) {
            XCTAssertEqual(frame.height, more.height, accuracy: 1, "\(name): \(label) is not an item like More (its height): \(line)")
            XCTAssertEqual(frame.midY, more.midY, accuracy: 1, "\(name): \(label) is not in More's row: \(line)")
        }
        for index in 1..<frames.count {
            let gap = frames[index].minX - frames[index - 1].maxX
            XCTAssertGreaterThanOrEqual(gap, -1, "\(name): \(names[index]) is not after \(names[index - 1]): \(line)")
            XCTAssertLessThanOrEqual(gap, Self.maxGap, "\(name): \(names[index - 1]) and \(names[index]) are in two groups (\(gap) pt apart): \(line)")
        }
        let span = frames[2].maxX - frames[0].minX
        XCTAssertLessThanOrEqual(span, Self.maxGroupWidth, "\(name): the trailing items span \(span) pt, more than one group: \(line)")
        XCTAssertTrue(selected(item(bar, shown)), "\(name): \(shown) is shown but not selected: \(line)")
        let other = shown == "Preview" ? "Source" : "Preview"
        XCTAssertFalse(selected(item(bar, other)), "\(name): \(other) is selected but not shown: \(line)")
    }

    // MARK: Helpers

    @MainActor
    private func launch(look: String) -> XCUIApplication {
        XCUIDevice.shared.appearance = look == "dark" ? .dark : .light
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", look,
                                "-AppleInterfaceStyle", look == "dark" ? "Dark" : "Light",
                                "-cmux-mobile-demo", "file-preview"]
        app.launch()
        return app
    }

    /// The bar's item called `label` (its accessibility label), whatever draws it.
    @MainActor
    private func item(_ bar: XCUIElement, _ label: String) -> XCUIElement {
        bar.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
    }

    /// Taps the bar's `label` item, or (when the bar has no such item) the segmented control's
    /// `segment`, so the base build's frames of each mode are taken too.
    @MainActor
    private func tapMode(_ bar: XCUIElement, _ label: String, segment: Int) {
        let target = item(bar, label)
        if target.exists {
            target.tap()
        } else if bar.segmentedControls.count > 0 {
            bar.segmentedControls.firstMatch.buttons.element(boundBy: segment).tap()
        } else {
            XCTFail("no \(label) in the bar\n\(bar.debugDescription)")
        }
    }

    /// Selected as a toolbar toggle or a segment says it: the selected trait, or a value of 1.
    @MainActor
    private func selected(_ element: XCUIElement) -> Bool {
        guard element.exists else { return false }
        if element.isSelected { return true }
        if let value = element.value as? String { return value == "1" }
        if let value = element.value as? NSNumber { return value.boolValue }
        return false
    }

    /// Scrolls the page (rendered or source) about a screen down, so it runs under the bar.
    @MainActor
    private func scroll(_ app: XCUIApplication, look: String) {
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.78))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32))
        from.press(forDuration: 0.05, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 0.3)
        pause(1.2)
    }

    /// `image` cut to `rect` (points, from the top left), when the screenshot has a CGImage.
    static func crop(_ image: UIImage, to rect: CGRect, screenWidth: CGFloat) -> UIImage {
        guard let cg = image.cgImage, screenWidth > 0 else { return image }
        let scale = CGFloat(cg.width) / screenWidth
        let pixels = CGRect(x: rect.minX * scale, y: max(0, rect.minY * scale), width: rect.width * scale, height: rect.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        guard !pixels.isEmpty, let cut = cg.cropping(to: pixels) else { return image }
        return UIImage(cgImage: cut)
    }

    private func waitFor(_ timeout: TimeInterval, _ condition: @escaping () -> Bool) -> Bool {
        let predicate = NSPredicate { _, _ in condition() }
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: nil)], timeout: timeout) == .completed
    }

    private func pause(_ seconds: TimeInterval) {
        _ = XCTWaiter().wait(for: [XCTestExpectation(description: "settle")], timeout: seconds)
    }

    private func attach(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func attachText(_ text: String, _ name: String) {
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
