import UIKit
import XCTest

/// No highlight after-effect on a Workspaces row (Aziz 2026-12-03: "I still see the highlighting
/// after-effect from clicking a workspace, which I hate"). Once the finger is up the opened row is
/// drawn as every other row: when the list shows again after Back or the back swipe, and after,
/// in light and dark. The row's background is the median of its pixels (its text covers a small
/// part of it), read against a row that was never touched.
///
/// Each step prints `NAVT flow=<id> event=stimulus|end t=<epoch>`: with the fleet step's `video`
/// argument the clips cut from `ui-video.mp4` show the same moments frame by frame.
final class WorkspaceRowNoHighlightUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor
    func testOpenedRowKeepsNoHighlightLight() { openedRowKeepsNoHighlight(appearance: "light") }

    @MainActor
    func testOpenedRowKeepsNoHighlightDark() { openedRowKeepsNoHighlight(appearance: "dark") }

    @MainActor
    private func openedRowKeepsNoHighlight(appearance: String) {
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmux-mobile-no-restore", "-cmuxMobile.settings.appearance", appearance,
                                "-cmux-mobile-tab", "workspaces"]
        app.launchArguments += ZeroArm.arguments
        app.launch()
        app.passFirstRunSetup()
        let row = app.buttons["workspace.row.ws-cmux"]
        XCTAssertTrue(row.waitForExistence(timeout: 30), "ws-cmux row\n\(app.debugDescription)")
        let others = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'workspace.row.' AND identifier != 'workspace.row.ws-cmux'"))
        let other = others.element(boundBy: 0)
        XCTAssertTrue(other.waitForExistence(timeout: 10), "a second row to compare with")
        let page = app.descendants(matching: .any)["workspace.ws-cmux"]
        pause(1.5)
        for way in ["button", "swipe"] {
            pause(1.0)
            mark("ws-highlight-\(appearance)-\(way)-open", "stimulus")
            row.tap()
            // While the page comes in (kept for the report; the list moves under it).
            shoot("open-\(appearance)-\(way)")
            XCTAssertTrue(page.waitForExistence(timeout: 10), "the workspace opens")
            pause(1.8)
            mark("ws-highlight-\(appearance)-\(way)-open", "end")
            pause(1.0)
            mark("ws-highlight-\(appearance)-\(way)-back", "stimulus")
            if way == "button" { back(app).tap() } else { edgeSwipe(app) }
            XCTAssertTrue(row.waitForExistence(timeout: 10), "back on the list")
            // The first look is mid-transition (kept for the report). From 0.6 s the list is
            // settled, and a return flash (#56970: a 0.3 s hold and a 0.35 s fade after the
            // pop) or a deselect fade would still show: none may.
            var previous = 0.0
            for delay in [0.2, 0.6, 1.0, 1.6] {
                pause(delay - previous)
                previous = delay
                let image = shoot("back-\(appearance)-\(way)-\(Int(delay * 1000))ms")
                guard delay >= 0.6 else { continue }
                let tint = Self.tint(of: row.frame, against: other.frame, in: image)
                XCTAssertLessThanOrEqual(tint ?? 99, 3,
                                         "\(appearance), back by \(way): the opened row's background is \(tint.map(String.init) ?? "unreadable") levels off an untouched row's \(Int(delay * 1000)) ms after")
            }
            mark("ws-highlight-\(appearance)-\(way)-back", "end")
        }
    }

    // MARK: Helpers

    @MainActor
    private func back(_ app: XCUIApplication) -> XCUIElement {
        let workspaces = app.buttons["Workspaces"].firstMatch
        if workspaces.exists, workspaces.isHittable { return workspaces }
        return app.buttons.matching(NSPredicate(format: "label ==[c] 'Back'")).firstMatch
    }

    /// An interactive back swipe from the left edge.
    @MainActor
    private func edgeSwipe(_ app: XCUIApplication) {
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.005, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)),
                   withVelocity: 400, thenHoldForDuration: 0.05)
    }

    @discardableResult
    private func shoot(_ name: String) -> UIImage {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return shot.image
    }

    private func mark(_ flow: String, _ event: String) {
        print("NAVT flow=\(flow) event=\(event) t=\(String(format: "%.3f", Date().timeIntervalSince1970))")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// How far (0-255, the largest channel) the median pixel of `frame` is from the median pixel of
    /// `reference` in `image` (points): a row's background against another's.
    static func tint(of frame: CGRect, against reference: CGRect, in image: UIImage) -> Int? {
        guard let cg = image.cgImage else { return nil }
        let scale = CGFloat(cg.width) / max(image.size.width, 1)
        let (width, height) = (cg.width, cg.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn: Bool = bytes.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        func median(_ rect: CGRect) -> [Int]? {
            let r = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
                .intersection(CGRect(x: 0, y: 0, width: width, height: height))
            guard r.width > 4, r.height > 4 else { return nil }
            var channels: [[Int]] = [[], [], []]
            var y = Int(r.minY)
            while y < Int(r.maxY) {
                var x = Int(r.minX)
                while x < Int(r.maxX) {
                    let i = (y * width + x) * 4
                    for c in 0..<3 { channels[c].append(Int(bytes[i + c])) }
                    x += 3
                }
                y += 3
            }
            return channels.map { $0.sorted()[$0.count / 2] }
        }
        guard let a = median(frame), let b = median(reference) else { return nil }
        return zip(a, b).map { abs($0 - $1) }.max()
    }
}
