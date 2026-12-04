import XCTest

/// Aziz, 2026-12-04 (iPhone, terminal tab, dark): "when the composer bar text is long (after about 7 lines)
/// the glass objects in the composer bar obtain an unsightly border that makes them look less glassy.
/// remove that border and fix."
///
/// Every glass object in a composer keeps the same borderless Liquid Glass edge at every height. The test
/// types up to twelve short lines (one line each, no wrapping) into the terminal composer and the agent
/// chat's composer, and at 1, 3, 6, 7, 8 and 12 lines measures how much brighter the glass's outer edge
/// is than the glass just inside it, along a row of pixels that crosses the edge where no text is drawn:
/// the paperclip circle's left edge and the field's left edge (terminal), the card's left edge (chat).
/// The broken build drew a light rim of about 55 luma over a flat fill once the field grew past six
/// lines (the photo's 106 over 49); at one line the same edge is soft. An edge more than `allowance`
/// brighter than its own one-line state fails. Screenshots of each step and every profile are attached.
final class ComposerGlassRimUITests: XCTestCase {
    /// How much brighter (luma, 0-255) an edge may get than at one line before it counts as a rim.
    private static let allowance = 12.0
    private static let counts = [1, 3, 6, 7, 8, 12]
    private var probeCounts: [Int]?

    override func setUp() {
        continueAfterFailure = true
    }

    @MainActor func testTerminalComposerGlassDark() throws { try terminal(look: "dark", appearance: .dark) }
    @MainActor func testTerminalComposerGlassLight() throws { try terminal(look: "light", appearance: .light) }
    @MainActor func testChatComposerGlassDark() throws { try chat(look: "dark", appearance: .dark) }
    @MainActor func testChatComposerGlassLight() throws { try chat(look: "light", appearance: .light) }

    // GLASS PROBE (temporary, not for merge).
    @MainActor func testGlassProbeVariants() throws {
        let list = ProcessInfo.processInfo.environment["CMUX_GLASS_PROBE_VARIANTS"] ?? "base,nc,nc-plain,nc-uikit,nc-own,nc-clear"
        for variant in list.split(separator: ",").map(String.init) {
            try terminal(look: "probe-\(variant)", appearance: .dark, probe: variant == "base" ? "" : variant, counts: [1, 12])
        }
    }

    @MainActor
    private func terminal(look: String, appearance: XCUIDevice.Appearance, probe: String? = nil, counts: [Int]? = nil) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        if let probe { app.launchEnvironment["CMUX_COMPOSER_GLASS_PROBE"] = probe }
        probeCounts = counts
        defer { probeCounts = nil }
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "ws-terminal-idle"]
        app.launch()
        defer { app.terminate() }
        let field = app.textViews["terminal.composer.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 30), "\(look): the composer field\n\(app.debugDescription)")
        let attach = app.descendants(matching: .any)["terminal.composer.attach"].firstMatch
        XCTAssertTrue(attach.waitForExistence(timeout: 10), "\(look): the paperclip\n\(app.debugDescription)")
        field.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
        try walk(app, field, name: "terminal-\(look)") { shot, scale in
            let clip = attach.frame, text = field.frame
            // The circle's left edge, at its centre line: the glyph is 15 pt wide in the middle, so the
            // first 12 pt inside the edge are plain glass.
            let circle = Self.edge(shot, scale: scale, y: clip.midY, from: clip.minX - 5, to: clip.minX + 11)
            // The field's left edge, half way down: between the circle and the text there is only the
            // 8 pt gap and the field's 14 pt leading padding, no text.
            let fieldEdge = Self.edge(shot, scale: scale, y: text.midY, from: clip.maxX + 2, to: text.minX - 3)
            return ["circle": circle, "field": fieldEdge]
        }
    }

    @MainActor
    private func chat(look: String, appearance: XCUIDevice.Appearance) throws {
        XCUIDevice.shared.appearance = appearance
        defer { XCUIDevice.shared.appearance = .dark }
        let app = XCUIApplication()
        app.launchEnvironment["CMUX_MOBILE_MOCK_AUTH"] = "1"
        app.launchArguments += ["-cmuxMobile.setupComplete", "YES", "-cmux-mobile-demo", "kbd-chat"]
        app.launch()
        defer { app.terminate() }
        let field = app.textViews["chat.composer.field"]
        if !field.waitForExistence(timeout: 30) { app.buttons["agentChat.composer.collapsed"].firstMatch.tap() }
        XCTAssertTrue(field.waitForExistence(timeout: 10), "\(look): the chat composer field\n\(app.debugDescription)")
        if !app.keyboards.firstMatch.exists { field.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10), "\(look): the keyboard comes up")
        try walk(app, field, name: "chat-\(look)") { shot, scale in
            let text = field.frame
            // The card's left edge, half way down the field: the card is 12 pt in from the screen's edge and
            // the field 16 pt in from the card's, so the row runs from the screen's edge into the padding.
            let card = Self.edge(shot, scale: scale, y: text.midY, from: max(1, text.minX - 27), to: text.minX - 4)
            return ["card": card]
        }
    }

    /// Types `counts` lines, measures each edge at each count, and compares every count with one line.
    @MainActor
    private func walk(_ app: XCUIApplication, _ field: XCUIElement, name: String,
                      measure: (CGImage, CGFloat) throws -> [String: Edge]) throws {
        // A draft kept from an earlier launch (the terminal keeps its draft) starts the walk at one line.
        if let kept = field.value as? String, !kept.isEmpty, kept != field.placeholderValue {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: kept.count + 2))
        }
        var lines = 1
        field.typeText("line 1")
        var report: [String] = []
        var first: [String: Edge] = [:]
        for count in probeCounts ?? Self.counts {
            while lines < count {
                lines += 1
                field.typeText("\nline \(lines)")
            }
            // Let the field's growth and the glass's own resize animation settle.
            Thread.sleep(forTimeInterval: 1.2)
            let screen = app.screenshot()
            let shot = XCTAttachment(screenshot: screen)
            shot.name = "\(name)-\(count)-lines"
            shot.lifetime = .keepAlways
            add(shot)
            let cg = try XCTUnwrap(screen.image.cgImage)
            let scale = CGFloat(cg.width) / app.frame.width
            let edges = try measure(cg, scale)
            if count == 1 { first = edges }
            for (key, edge) in edges.sorted(by: { $0.key < $1.key }) {
                let base = first[key]?.rim ?? edge.rim
                report.append(String(format: "%@ %@ lines=%d field=%@ rim=%.1f (1 line %.1f) peak=%.0f inside=%.0f outside=%.0f profile=%@",
                                     name, key, count, "\(field.frame)", edge.rim, base, edge.peak, edge.inside, edge.outside,
                                     edge.profile.map { String(format: "%.0f", $0) }.joined(separator: " ")))
                XCTAssertLessThanOrEqual(edge.rim, base + Self.allowance,
                                         "\(name) \(key): at \(count) lines the glass edge is a rim \(edge.rim) luma over its fill (one line: \(base)); profile \(edge.profile)")
            }
        }
        let text = report.joined(separator: "\n")
        print(text)
        let note = XCTAttachment(string: text)
        note.name = "\(name)-edges"
        note.lifetime = .keepAlways
        add(note)
    }

    /// A row of lumas across one glass edge, outside to inside. `rim`: how far the brightest pixel of the
    /// edge stands above the glass's own fill just inside it (and above the backdrop outside it).
    struct Edge {
        var profile: [Double]
        var peak: Double { profile.max() ?? 0 }
        var inside: Double { Array(profile.suffix(3)).reduce(0, +) / Double(max(1, min(3, profile.count))) }
        var outside: Double { Array(profile.prefix(3)).reduce(0, +) / Double(max(1, min(3, profile.count))) }
        var rim: Double { peak - max(inside, outside) }
    }

    /// Rec. 709 lumas (0-255) of the pixels on row `y` from `from` to `to` (points), each averaged over the
    /// row and the rows a pixel above and below it.
    static func edge(_ cg: CGImage, scale: CGFloat, y: CGFloat, from: CGFloat, to: CGFloat) -> Edge {
        let width = cg.width, height = cg.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return Edge(profile: []) }
        let row = min(max(1, Int(y * scale)), height - 2)
        let x0 = min(max(0, Int(from * scale)), width - 1), x1 = min(max(0, Int(to * scale)), width - 1)
        guard x1 > x0 else { return Edge(profile: []) }
        var values: [Double] = []
        for x in x0...x1 {
            var sum = 0.0
            for r in (row - 1)...(row + 1) {
                let i = (r * width + x) * 4
                sum += 0.2126 * Double(data[i]) + 0.7152 * Double(data[i + 1]) + 0.0722 * Double(data[i + 2])
            }
            values.append(sum / 3)
        }
        return Edge(profile: values)
    }
}
