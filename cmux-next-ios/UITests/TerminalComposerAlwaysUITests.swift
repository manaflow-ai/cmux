import XCTest

/// A terminal page's key row and composer are whole from the first frame in every state of its
/// link (Aziz, 2026-12-03: "The composer bar doesn't appear after launch ... the composer bar must
/// always exist in its entire form, there should never be a silly reason to hide it"). The page's
/// kept frame (a cold launch shows the page as last seen until the Mac's rows come) was drawn over
/// the whole page, the key row and the composer included, so a launch showed neither until the
/// attach; the placeholder page also had no `+`, so the field moved once the session came.
///
/// Each state is the `ws-terminal-states` demo (`CMUX_MOBILE_DEMO_TERMINAL_STATE`), held from the
/// page's first frame with a kept frame whose rows are drawn in green at its top. For each, the key
/// row's and the composer's controls are on screen and drawn (their pixels are not the frame's
/// flat background), at the same place in every state, and the kept frame still shows above them.
final class TerminalComposerAlwaysUITests: XCTestCase {
    /// The demo's states: no session yet (a cold launch), the session's link states, an ended
    /// shell, no kept frame (the skeleton) and a page paged away and back.
    static let states = ["cold", "connecting", "reattaching", "offline", "failed", "attached", "exited", "skeleton", "paged"]
    /// States whose page still shows the kept frame when checked.
    static let framed: Set<String> = ["cold", "connecting", "reattaching", "offline", "failed", "paged"]

    override func setUp() {
        // Every state is checked and shot even when one fails (the broken build's frames).
        continueAfterFailure = true
    }

    @MainActor
    func testComposerWholeInEveryStateDark() throws {
        try walk(look: "dark", appearance: .dark)
    }

    @MainActor
    func testComposerWholeInEveryStateLight() throws {
        try walk(look: "light", appearance: .light)
    }

    @MainActor
    private func walk(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        var places: [String: (field: CGRect, control: CGRect)] = [:]
        for state in Self.states {
            let app = XCUIApplication()
            app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
            app.launchEnvironment["CMUX_MOBILE_DEMO_TERMINAL_STATE"] = state
            app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-states"]
            app.launch()
            places[state] = try check(app, look: look, state: state)
            if state == "cold" {
                // Typing before the attach: the composer takes a draft, and the key row's keys take taps.
                // A real tap and typing, whatever isHittable said above.
                let field = app.textViews["terminal.composer.field"]
                field.tap()
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look) \(state): a tap on the field brings the keyboard")
                // A draft outlives the app (`ComposerDraftStore`), so the other appearance's walk
                // left "ls -la -h" for this tab and a cold start puts it back: start from an empty
                // field, the caret at its end.
                if let kept = field.value as? String, !kept.isEmpty {
                    field.coordinate(withNormalizedOffset: CGVector(dx: 0.97, dy: 0.5)).tap()
                    field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: kept.count))
                }
                field.typeText("ls -la")
                XCTAssertEqual(field.value as? String, "ls -la", "\(look) \(state): the composer takes typing before the attach")
                shoot(app.screenshot(), "\(look)-\(state)-typed")
                // Sent while no session exists: it waits as keys typed while a terminal attaches
                // do; no Mac comes in this demo, so past the hold (10 s) it is not sent, the
                // page says so in its top toast (never in the dock: Aziz, 2026-12-04), and the
                // draft comes back to edit.
                let dockBefore = (field: field.frame, control: app.buttons["terminal.key.control"].frame)
                app.buttons["terminal.composer.send"].tap()
                let notSent = app.descendants(matching: .any)["terminal.composer.notSent"]
                let control = app.buttons["terminal.key.control"]
                if notSent.waitForExistence(timeout: 20) {
                    XCTAssertEqual(field.value as? String, "ls -la", "\(look) \(state): the draft that was not sent comes back")
                    let mark = XCTAttachment(string: "\(look) not sent: \(notSent.label) at \(notSent.frame); field \(field.frame); control \(control.frame)")
                    mark.name = "\(look)-\(state)-notsent-frames"
                    mark.lifetime = .keepAlways
                    add(mark)
                    // The top toast, not the dock: above the key row, in the screen's top third,
                    // and the key row and the field stay where they were.
                    let window = app.windows.firstMatch.frame
                    XCTAssertLessThan(notSent.frame.maxY, control.frame.minY,
                                      "\(look) \(state): the not-sent note sits above the key row, not in the dock")
                    XCTAssertLessThan(notSent.frame.minY, window.minY + window.height / 3,
                                      "\(look) \(state): the not-sent note is the top toast")
                    XCTAssertEqual(field.frame.minY, dockBefore.field.minY, accuracy: 0.5,
                                   "\(look) \(state): the field kept its place")
                    XCTAssertEqual(control.frame.minY, dockBefore.control.minY, accuracy: 0.5,
                                   "\(look) \(state): the key row kept its place")
                    let marked = app.screenshot()
                    shoot(marked, "\(look)-\(state)-notsent")
                    let dock = control.frame.union(field.frame).offsetBy(dx: -window.minX, dy: -window.minY)
                    if let crop = try? Self.crop(marked.image, to: CGRect(x: 0, y: dock.minY - 12, width: window.width, height: dock.height + 24)
                        .intersection(CGRect(origin: .zero, size: window.size))) {
                        shoot(crop, "\(look)-\(state)-notsent-dock")
                    }
                } else {
                    XCTFail("\(look) \(state): keys too old to send are said not sent\n\(app.debugDescription)")
                    shoot(app.screenshot(), "\(look)-\(state)-notsent")
                }
                // Background and back: still whole.
                XCUIDevice.shared.press(.home)
                XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.wait(for: .runningBackgroundSuspended, timeout: 10))
                app.activate()
                XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
                _ = try check(app, look: look, state: "\(state)-foreground")
                // The mark stays until the person edits the draft that came back; their edit clears it.
                let kept = XCTAttachment(string: "\(look) \(state): not-sent mark after background and back: \(notSent.exists)")
                kept.name = "\(look)-\(state)-notsent-kept"
                kept.lifetime = .keepAlways
                add(kept)
                field.tap()
                field.typeText(" -h")
                _ = XCTWaiter.wait(for: [XCTestExpectation(description: "the edit draws")], timeout: 1)
                let edited = XCTAttachment(string: "\(look) \(state): after the person's edit: mark \(notSent.exists), draft \(field.value as? String ?? "?")")
                edited.name = "\(look)-\(state)-notsent-edited"
                edited.lifetime = .keepAlways
                add(edited)
                shoot(app.screenshot(), "\(look)-\(state)-edited")
            }
            app.terminate()
        }
        // One place in every state: no state moves the field or the key row.
        let reference = try XCTUnwrap(places["attached"])
        for (state, place) in places.sorted(by: { $0.key < $1.key }) {
            XCTAssertEqual(place.field.minX, reference.field.minX, accuracy: 0.5, "\(look) \(state): the field moved (a control missing beside it)")
            XCTAssertEqual(place.field.minY, reference.field.minY, accuracy: 0.5, "\(look) \(state): the field moved")
            XCTAssertEqual(place.control.minY, reference.control.minY, accuracy: 0.5, "\(look) \(state): the key row moved")
        }
    }

    /// The dock in `state`: every control there, hittable and drawn. Returns the field's and the
    /// Control key's frames.
    @MainActor
    private func check(_ app: XCUIApplication, look: String, state: String) throws -> (field: CGRect, control: CGRect) {
        let field = app.textViews["terminal.composer.field"]
        let compose = app.buttons["terminal.key.composer"]
        let control = app.buttons["terminal.key.control"]
        let attach = app.buttons["terminal.composer.attach"]
        let present = field.waitForExistence(timeout: 20)
        XCTAssertTrue(present, "\(look) \(state): composer field\n\(app.debugDescription)")
        let keyRow = control.waitForExistence(timeout: 5)
        XCTAssertTrue(keyRow, "\(look) \(state): key row")
        // The paged state settles after its swipe away and back (the demo's 3.5 s).
        _ = XCTWaiter.wait(for: [XCTestExpectation(description: "the state settles")], timeout: state == "paged" ? 5 : 1.5)
        // One of each on screen: a second (a neighbouring page's dock kept alive off screen) would
        // make the queries below read that one.
        let counts = ["terminal.composer.field": app.textViews.matching(identifier: "terminal.composer.field").count,
                      "terminal.key.composer": app.buttons.matching(identifier: "terminal.key.composer").count,
                      "terminal.key.control": app.buttons.matching(identifier: "terminal.key.control").count]
        let hittable = (field: field.exists && field.isHittable, compose: compose.exists && compose.isHittable,
                        control: control.exists && control.isHittable)
        let facts = XCTAttachment(string: "\(look) \(state): matches \(counts); hittable field \(hittable.field) compose \(hittable.compose) control \(hittable.control); field \(field.frame) compose \(compose.frame) control \(control.frame)")
        facts.name = "\(look)-\(state)-hit"
        facts.lifetime = .keepAlways
        add(facts)
        if !(hittable.field && hittable.compose && hittable.control) {
            let tree = XCTAttachment(string: app.debugDescription)
            tree.name = "\(look)-\(state)-tree"
            tree.lifetime = .keepAlways
            add(tree)
        }
        XCTAssertEqual(counts.values.max(), 1, "\(look) \(state): one field, compose key and Control key: \(counts)")
        XCTAssertTrue(hittable.field, "\(look) \(state): the field is there to type into")
        XCTAssertTrue(hittable.compose, "\(look) \(state): the compose key")
        XCTAssertTrue(hittable.control, "\(look) \(state): the Control key")
        XCTAssertTrue(attach.exists, "\(look) \(state): the composer's + menu\n\(app.debugDescription)")

        let shot = app.screenshot()
        shoot(shot, "\(look)-\(state)")
        guard present, keyRow else { return (.zero, .zero) }
        let window = app.windows.firstMatch.frame
        func local(_ rect: CGRect) -> CGRect { rect.offsetBy(dx: -window.minX, dy: -window.minY) }
        // Drawn, not covered: a covered control is the kept frame's flat background (spread ~0).
        let key = local(control.frame).insetBy(dx: control.frame.width * 0.15, dy: control.frame.height * 0.2)
        let keySpread = try Self.lumaSpread(shot.image, in: key)
        let composer = (attach.exists ? local(field.frame).union(local(attach.frame)) : local(field.frame)).insetBy(dx: -2, dy: -2)
        let composerSpread = try Self.lumaSpread(shot.image, in: composer)
        let note = XCTAttachment(string: "\(look) \(state): key spread \(keySpread), composer spread \(composerSpread)")
        note.name = "\(look)-\(state)-pixels"
        note.lifetime = .keepAlways
        add(note)
        shoot(try Self.crop(shot.image, to: local(control.frame).union(composer).insetBy(dx: -12, dy: -12)
            .intersection(CGRect(origin: .zero, size: window.size))), "\(look)-\(state)-dock")
        XCTAssertGreaterThan(keySpread, 40, "\(look) \(state): the Control key is drawn (not covered by the page's kept frame)")
        XCTAssertGreaterThan(composerSpread, 40, "\(look) \(state): the composer is drawn (not covered by the page's kept frame)")
        if Self.framed.contains(state) {
            // The kept frame still shows the page as last seen: its green prompt row at the top.
            let rows = CGRect(x: 8, y: 240, width: 240, height: 17)
            XCTAssertGreaterThan(try Self.greenPixels(shot.image, in: rows), 20, "\(look) \(state): the page's kept frame shows above the dock")
        }
        return (local(field.frame), local(control.frame))
    }

    @MainActor
    private func shoot(_ screenshot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func shoot(_ image: UIImage, _ name: String) {
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private static func crop(_ image: UIImage, to rect: CGRect) throws -> UIImage {
        let cg = try XCTUnwrap(image.cgImage)
        let scale = CGFloat(cg.width) / image.size.width
        let pixels = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        return UIImage(cgImage: try XCTUnwrap(cg.cropping(to: pixels)), scale: image.scale, orientation: .up)
    }

    /// RGBA bytes of `rect` (points) in a screenshot.
    private static func pixels(_ image: UIImage, in rect: CGRect) throws -> [UInt8] {
        let crop = try XCTUnwrap(try Self.crop(image, to: rect).cgImage)
        let width = crop.width, height = crop.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        XCTAssertTrue(drawn)
        return data
    }

    /// Max minus min Rec. 709 luma (0-255) of `rect`.
    private static func lumaSpread(_ image: UIImage, in rect: CGRect) throws -> Double {
        let data = try pixels(image, in: rect)
        let lumas = stride(from: 0, to: data.count, by: 4).map {
            0.2126 * Double(data[$0]) + 0.7152 * Double(data[$0 + 1]) + 0.0722 * Double(data[$0 + 2])
        }
        return (lumas.max() ?? 0) - (lumas.min() ?? 0)
    }

    /// Pixels of `rect` that are the kept frame's prompt green.
    private static func greenPixels(_ image: UIImage, in rect: CGRect) throws -> Int {
        let data = try pixels(image, in: rect)
        // Typed, one comparison per line: as one closure expression the compiler gave up on it.
        let isGreen: (Int) -> Bool = { i in
            let red = Int(data[i]), green = Int(data[i + 1]), blue = Int(data[i + 2])
            return green > red + 60 && green > blue + 60
        }
        return stride(from: 0, to: data.count, by: 4).filter(isGreen).count
    }
}
