import UIKit
import XCTest

/// Lab (not for merge): Chief's message box and New Message's (the conversation under To:) over each
/// conversation background, at 1, 3, 9 and 16 lines, in dark and light appearance: a crop of the
/// dock and the field's numbers (`BACKDROP` lines) for the report. The mock Chief's conversation
/// carries the background (`-cmux-mobile-chief-backdrop`), held still
/// (`-cmux-conversation-backdrop-still`) so a dynamic one reads the same at every height.
///
/// Over a background the field keeps the system glass, whose look on iOS 26 follows the shape's
/// height. The background changes from top to bottom, so the fill and the left and bottom rims are
/// read at fixed points of the screen (inside the one-line field), the same pixels of background
/// at every height; the top rim moves with the field, so the background just above it is read too.
final class ComposerBackdropSweepUITests: XCTestCase {
    override func setUp() { continueAfterFailure = true }

    /// Every background the picker offers (`ConversationBackgroundLook.all`), a solid color from its
    /// color well (dark and light), photos, and no background (the drawn look, the control).
    static let backdrops: [(String, String)] = [
        ("None", "none"),
        ("Ice", "color.ice"), ("Bubblegum", "color.bubblegum"), ("Mango", "color.mango"), ("Green Apple", "color.greenApple"),
        ("Silver", "color.silver"), ("Tangerine", "color.tangerine"), ("Cherry", "color.cherry"), ("Magenta", "color.magenta"),
        ("Plum", "color.plum"), ("Deep Sea", "color.deepSea"), ("Stone", "color.stone"), ("Carbon", "color.carbon"),
        ("Sky Clear", "sky.clear"), ("Sky Sunrise", "sky.sunrise"), ("Sky Sunset", "sky.sunset"), ("Sky Dusk", "sky.dusk"),
        ("Water Light", "water.light"), ("Water Deep Sea", "water.deepSea"),
        ("Aurora Green", "aurora.green"), ("Aurora Purple", "aurora.purple"),
        ("Glitter Pink", "glitter.pink"), ("Glitter Gold", "glitter.gold"), ("Glitter Silver", "glitter.silver"),
        ("Custom dark", "#1C2A3A"), ("Custom light", "#F2E6D8"),
        ("Photo bright", "photo-bright"), ("Photo dark", "photo-dark"),
        ("Library bright", "sample-bright"), ("Library dark", "sample-dark"),
    ]
    /// The backgrounds the design options are shown over.
    static let optionBackdrops: [(String, String)] = [
        ("Deep Sea", "color.deepSea"), ("Carbon", "color.carbon"), ("Plum", "color.plum"), ("Sky Dusk", "sky.dusk"),
        ("Aurora Green", "aurora.green"), ("Glitter Gold", "glitter.gold"), ("Water Deep Sea", "water.deepSea"),
        ("Photo dark", "photo-dark"), ("Photo bright", "photo-bright"), ("Ice", "color.ice"),
    ]

    static let pilotBackdrops: [(String, String)] = [
        ("Deep Sea", "color.deepSea"), ("Photo dark", "photo-dark"), ("Library dark", "sample-dark"), ("Aurora Green", "aurora.green"),
    ]

    @MainActor func testChiefPilot() throws {
        for (name, spec) in Self.pilotBackdrops { sweep(surface: "chief", name, spec, setting: "normal") }
    }

    /// Both design options over the pilot's four backgrounds.
    @MainActor func testChiefPilotOptions() throws {
        for option in ["drawn", "blur"] {
            for (name, spec) in Self.pilotBackdrops { sweep(surface: "chief", name, spec, setting: "normal", option: option) }
        }
    }

    @MainActor func testChief() throws { for (name, spec) in Self.backdrops { sweep(surface: "chief", name, spec, setting: "normal") } }
    @MainActor func testNewMessage() throws { for (name, spec) in Self.backdrops { sweep(surface: "new-message", name, spec, setting: "normal") } }

    @MainActor func testChiefReduceTransparency() throws { try withSetting("Reduce Transparency") { for (n, s) in Self.backdrops { sweep(surface: "chief", n, s, setting: "rt") } } }
    @MainActor func testChiefIncreaseContrast() throws { try withSetting("Increase Contrast") { for (n, s) in Self.backdrops { sweep(surface: "chief", n, s, setting: "ic") } } }
    @MainActor func testNewMessageReduceTransparency() throws { try withSetting("Reduce Transparency") { for (n, s) in Self.backdrops { sweep(surface: "new-message", n, s, setting: "rt") } } }
    @MainActor func testNewMessageIncreaseContrast() throws { try withSetting("Increase Contrast") { for (n, s) in Self.backdrops { sweep(surface: "new-message", n, s, setting: "ic") } } }

    /// The design options (`ConversationComposerView+BackdropLab`), Chief, normal settings.
    @MainActor func testChiefOptionDrawn() throws { for (n, s) in Self.optionBackdrops { sweep(surface: "chief", n, s, setting: "normal", option: "drawn") } }
    @MainActor func testChiefOptionBlur() throws { for (n, s) in Self.optionBackdrops { sweep(surface: "chief", n, s, setting: "normal", option: "blur") } }

    @MainActor private func withSetting(_ label: String, _ body: () -> Void) throws {
        guard setDisplay(label, on: true) else { XCTFail("no \(label)"); return }
        defer { _ = setDisplay(label, on: false) }
        body()
    }

    // MARK: One background

    @MainActor
    private func sweep(surface: String, _ name: String, _ spec: String, setting: String, option: String? = nil) {
        XCUIDevice.shared.appearance = .dark
        defer { XCUIDevice.shared.appearance = .dark }
        let newMessage = surface == "new-message"
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmuxMobile.settings.appearance", "system",
                                "-cmux-mobile-demo", newMessage ? "new-message" : "chief-open",
                                "-cmux-conversation-backdrop-still"]
        if spec != "none" { app.launchArguments += ["-cmux-mobile-chief-backdrop", spec] }
        if let option { app.launchArguments += ["-cmux-composer-backdrop-option", option] }
        app.launch()
        defer { app.terminate() }
        let tag = option.map { "\(setting)-\($0)" } ?? setting
        let key = spec.replacingOccurrences(of: "#", with: "hex").replacingOccurrences(of: ",", with: "-")

        var field = app.textViews["conversation.composer.text"].firstMatch
        var plus = app.buttons["conversation.composer.plus"].firstMatch
        if newMessage {
            app.passFirstRunSetup(appearTimeout: 6)
            guard app.openNewMessageFromChief() else { XCTFail("\(name): New Message\n\(app.debugDescription)"); return }
            let list = app.tables["conversation.compose.suggestions"]
            let chief = list.cells["conversation.compose.suggestion.chief:mac"]
            guard list.waitForExistence(timeout: 10), chief.waitForExistence(timeout: 10) else {
                XCTFail("\(name): the Mac's Chief in New Message's list\n\(app.debugDescription)"); return
            }
            chief.tap()
            let existing = app.descendants(matching: .any)["conversation.compose.existing"]
            field = existing.descendants(matching: .textView).matching(identifier: "conversation.composer.text").firstMatch
            plus = existing.descendants(matching: .button).matching(identifier: "conversation.composer.plus").firstMatch
        }
        guard field.waitForExistence(timeout: 30) else { XCTFail("\(name): the message box\n\(app.debugDescription)"); return }
        // The background (a photo decodes) and the transcript settle.
        Thread.sleep(forTimeInterval: 3)
        // The first launch on a fresh simulator can miss the first tap (no keyboard): tap once more.
        field.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 8) {
            field.tap()
            guard app.keyboards.firstMatch.waitForExistence(timeout: 12) else { XCTFail("\(name): the keyboard"); return }
        }
        if let value = field.value as? String, !value.isEmpty, field.frame.height > 45 {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: value.count))
        }
        var one: CGRect?
        var typed = 0
        var lines: [String] = []
        for count in [1, 3, 9, 16] {
            field.typeText((typed + 1...count).map { $0 == 1 ? "line 1" : "\nline \($0)" }.joined())
            typed = count
            Thread.sleep(forTimeInterval: 1.4)
            let glass = Self.glass(field.frame)
            if one == nil { one = glass }
            for appearance in [XCUIDevice.Appearance.dark, .light] {
                if XCUIDevice.shared.appearance != appearance {
                    XCUIDevice.shared.appearance = appearance
                    Thread.sleep(forTimeInterval: 1.6)
                }
                let line = read(app, surface: surface, name: name, key: key, tag: tag, lines: count,
                                appearance: appearance == .dark ? "dark" : "light",
                                glass: Self.glass(field.frame), one: one ?? glass, circle: plus.exists ? plus.frame : nil)
                lines.append(line)
            }
            XCUIDevice.shared.appearance = .dark
            Thread.sleep(forTimeInterval: 1.0)
        }
        let note = XCTAttachment(string: lines.joined(separator: "\n"))
        note.name = "backdrop-\(surface)-\(tag)-\(key)-numbers"
        note.lifetime = .keepAlways
        add(note)
    }

    /// The field's glass: 16 pt left of the text view (`fieldTextInset`), the text view's height,
    /// to 16 pt past its right edge.
    private static func glass(_ field: CGRect) -> CGRect {
        CGRect(x: field.minX - 16, y: field.minY, width: field.width + 32, height: field.height)
    }

    @MainActor
    private func read(_ app: XCUIApplication, surface: String, name: String, key: String, tag: String, lines: Int,
                      appearance: String, glass: CGRect, one: CGRect, circle: CGRect?) -> String {
        let screen = app.screenshot()
        let window = app.windows.firstMatch.frame
        guard let cg = screen.image.cgImage, window.width > 0, let pixels = BackdropPixels(screen.image) else {
            return "{\"error\":\"no pixels\",\"name\":\"\(name)\"}"
        }
        let scale = Double(cg.width) / window.width
        // The dock and 420 pt above the field's bottom (the 16-line field and the background over it),
        // the same window rows at every height, at 1x, JPEG.
        let bottom = max(glass.maxY, circle?.maxY ?? 0) + 14
        let cropRect = CGRect(x: 0, y: (bottom - 440) * scale, width: Double(cg.width), height: 440 * scale).integral
        if let part = cg.cropping(to: cropRect) {
            let size = CGSize(width: Double(part.width) / scale, height: Double(part.height) / scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                UIImage(cgImage: part).draw(in: CGRect(origin: .zero, size: size))
            }
            if let jpeg = small.jpegData(compressionQuality: 0.82) {
                let shot = XCTAttachment(data: jpeg, uniformTypeIdentifier: "public.jpeg")
                shot.name = "backdrop-\(surface)-\(tag)-\(key)-\(appearance)-\(String(format: "%02d", lines))"
                shot.lifetime = .keepAlways
                add(shot)
            }
        }
        func px(_ v: CGFloat) -> Int { Int((Double(v) * scale).rounded(.down)) }
        func rgb(_ x: CGFloat, _ y: CGFloat) -> [Int] { pixels.rgb(px(x), px(y)).map(Int.init) }
        func luma(_ x: CGFloat, _ y: CGFloat) -> Double { pixels.luma(px(x), px(y)) }
        func json(_ values: [Int]) -> String { "[" + values.map(String.init).joined(separator: ",") + "]" }
        /// The brightest pixel from the edge inward over `reach` pt (the background outside the edge
        /// can be as bright as a light glass's rim).
        func rim(_ x: CGFloat, _ y: CGFloat, dx: CGFloat, dy: CGFloat, reach: CGFloat = 3) -> Double {
            let step = 1 / CGFloat(scale)
            return stride(from: 0, through: reach, by: step).map { luma(x + dx * $0, y + dy * $0) }.max() ?? 0
        }
        // Fixed points, inside the one-line field: the background under them is the same at every height.
        let fixedY = one.midY
        let rimX = glass.minX + glass.width * 0.62
        let parts = [
            "\"surface\":\"\(surface)\"", "\"name\":\"\(name)\"", "\"key\":\"\(key)\"", "\"tag\":\"\(tag)\"",
            "\"lines\":\(lines)", "\"appearance\":\"\(appearance)\"", "\"scale\":\(scale)",
            "\"glass\":[\(glass.minX),\(glass.minY),\(glass.width),\(glass.height)]",
            "\"crop\":[\(bottom - 440),\(bottom)]",
            "\"fill\":\(json(rgb(glass.minX + 8, fixedY)))",
            "\"fillLuma\":\(luma(glass.minX + 8, fixedY))",
            "\"fillMid\":\(json(rgb(glass.minX + 8, glass.midY)))",
            "\"fillCenter\":\(json(rgb(glass.midX, fixedY)))",
            "\"left\":\(rim(glass.minX, fixedY, dx: 1, dy: 0))",
            "\"bottom\":\(rim(rimX, glass.maxY, dx: 0, dy: -1, reach: 8))",
            "\"top\":\(rim(rimX, glass.minY, dx: 0, dy: 1))",
            "\"aboveTop\":\(json(rgb(rimX, glass.minY - 6)))",
            "\"besideFill\":\(json(rgb(window.maxX - 3, fixedY)))",
            "\"besideTop\":\(json(rgb(window.maxX - 3, glass.minY + 10)))",
            "\"circleFill\":\(circle.map { json(rgb($0.minX + 6, $0.midY)) } ?? "null")",
            "\"circleRim\":\(circle.map { "\(rim($0.minX, $0.midY, dx: 1, dy: 0))" } ?? "null")",
        ]
        let line = "{" + parts.joined(separator: ",") + "}"
        print("BACKDROP \(line)")
        return line
    }

    /// Settings > Accessibility > Display & Text Size > LABEL. False when it could not be set.
    @MainActor private func setDisplay(_ label: String, on: Bool) -> Bool {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.terminate()
        settings.launch()
        defer { settings.terminate() }
        func tapText(_ text: String) -> Bool {
            let element = settings.staticTexts[text].firstMatch
            for _ in 0..<6 where !(element.exists && element.isHittable) {
                if element.waitForExistence(timeout: 2), element.isHittable { break }
                settings.swipeUp(velocity: .slow)
            }
            guard element.exists else { return false }
            element.tap()
            return true
        }
        var toggle = settings.switches[label].firstMatch
        if !toggle.waitForExistence(timeout: 2) {
            if !settings.staticTexts["Display & Text Size"].firstMatch.exists { _ = tapText("Accessibility") }
            _ = tapText("Display & Text Size")
            toggle = settings.switches[label].firstMatch
        }
        for _ in 0..<6 where !(toggle.exists && toggle.isHittable) {
            if toggle.waitForExistence(timeout: 2), toggle.isHittable { break }
            settings.swipeUp(velocity: .slow)
        }
        guard toggle.exists else { return false }
        for _ in 0..<2 where ((toggle.value as? String) == "1") != on {
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.5)).tap()
            Thread.sleep(forTimeInterval: 1)
        }
        let shot = XCTAttachment(screenshot: settings.screenshot())
        shot.name = "settings-\(label)-\(on ? "on" : "off")"
        shot.lifetime = .keepAlways
        add(shot)
        return ((toggle.value as? String) == "1") == on
    }
}

private struct BackdropPixels {
    let width: Int
    let height: Int
    private let data: [UInt8]

    init?(_ image: UIImage) {
        guard let cg = image.cgImage else { return nil }
        width = cg.width
        height = cg.height
        var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                          bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
            return true
        }
        guard drawn else { return nil }
        data = bytes
    }

    func rgb(_ x: Int, _ y: Int) -> [UInt8] {
        let x = min(max(x, 0), width - 1), y = min(max(y, 0), height - 1)
        let i = (y * width + x) * 4
        return [data[i], data[i + 1], data[i + 2]]
    }

    func luma(_ x: Int, _ y: Int) -> Double {
        let c = rgb(x, y)
        return 0.2126 * Double(c[0]) + 0.7152 * Double(c[1]) + 0.0722 * Double(c[2])
    }
}
