import XCTest

/// Chief's message box keeps one rim wherever the reader is (FlowSuite `chief-field-rim-steady`).
///
/// Aziz, 2026-12-12, on an iPhone 17 Pro Max (iOS 26.4): "why does the stroke of the composer bar
/// change from solid all the way to the typical glass stroke after scrolling a tad bit up". On
/// iOS 26 over a dark background the field drew its own surface on the newest message (an even rim
/// on every side) and was the system's glass as soon as a message was behind it, and the glass's
/// rim is not even: it is lit toward the top left and the bottom right and dim at the other two
/// corners. In his recording the rim around the caps read 35-39 at rest and, a few points up, 46-55
/// at the upper left and lower right and 22-33 at the lower left and upper right.
///
/// Read here, from a screenshot at each place: the rim around the field's lower corners and along
/// its bottom edge, which no message is behind when the reader is a few points up. They may not
/// differ between the newest message, a few points up, and back, with a draft of one line and of
/// two. A taller draft over the plain background draws its own surface (iOS 26's glass changes
/// with its height there, `ComposerFieldLook`): its readings are attached, not judged.
final class ChiefComposerRimUITests: ChiefBenchCase {
    /// How far a rim reading may move between two places (luma, 0-255). The system's glass moves
    /// by up to 4 as what is near it changes; the swap moved the lower corners by 8 to 15.
    static let steady = 6.0

    @MainActor func testTheRimIsOneLookOnTheNewestMessageAndATadUp() throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 400, appearance: "dark")
        send("open")
        pause(2.5)
        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer's field")

        var lines: [String] = []
        for draft in [(name: "1-line", text: ""), (name: "2-lines", text: "one\ntwo"), (name: "3-lines", text: "\nthree"), (name: "6-lines", text: "\nfour\nfive\nsix")] {
            if !draft.text.isEmpty {
                send("type", ["text": draft.text])
                pause(1.2)
            }
            // The field's shape, from the pixels on the newest message (the plain background is
            // around it there), then the same places a few points up, far up, and back.
            let rest = try XCTUnwrap(read("\(draft.name)-0-rest", shape: nil, textView: field.frame), "\(draft.name): the field's pixels")
            send("scroll", ["screens": -0.02])
            pause(1.0)
            let tad = try XCTUnwrap(read("\(draft.name)-1-a-tad-up", shape: rest.shape, textView: field.frame))
            send("scroll", ["screens": -1.6])
            pause(1.0)
            let far = try XCTUnwrap(read("\(draft.name)-2-far-up", shape: rest.shape, textView: field.frame))
            send("bottom")
            pause(1.2)
            let back = try XCTUnwrap(read("\(draft.name)-3-back", shape: rest.shape, textView: field.frame))
            for reading in [rest, tad, far, back] { lines.append(reading.line) }
            XCTAssertGreaterThan(tad.above, rest.above + 8, "\(draft.name): a few points up a message is just above the field (level \(Int(tad.above)) against \(Int(rest.above)))")
            // Two lines and under: one look everywhere. A taller draft is reported only.
            guard rest.shape.height <= 66 else { continue }
            for (name, other) in [("a tad up", tad), ("back on the newest message", back)] {
                for (place, level) in rest.lower.sorted(by: { $0.key < $1.key }) {
                    let moved = abs((other.lower[place] ?? 0) - level)
                    XCTAssertLessThanOrEqual(moved, Self.steady, "\(draft.name), \(name): the rim at \(place) reads \(Int(other.lower[place] ?? 0)) against \(Int(level)) on the newest message")
                }
            }
        }
        send("clear")
        let numbers = lines.joined(separator: "\n")
        print("CMUX_COMPOSER_RIM\n\(numbers)")
        let note = XCTAttachment(string: numbers)
        note.name = "composer-rim-numbers"
        note.lifetime = .keepAlways
        add(note)
    }

    /// Over a light background the field was the system's glass at every place before this flow and
    /// still is (`ComposerFieldLook.current` is nil there): its fill, read inside the field's lower
    /// right where no message is behind it a few points up, is the light glass on the newest message,
    /// a few points up and back, and does not move between them. A frame of each is attached.
    @MainActor func testTheLightFieldIsTheSameGlassOnTheNewestMessageAndATadUp() throws {
        defer { app?.terminate() }
        try launch(fresh: true, history: 400, appearance: "light")
        send("open")
        pause(2.5)
        let field = app.textViews["conversation.composer.text"]
        XCTAssertTrue(field.waitForExistence(timeout: 10), "the composer's field")
        func fill(_ state: String) throws -> Double {
            let screen = XCUIScreen.main.screenshot()
            let attachment = XCTAttachment(screenshot: screen)
            attachment.name = "composer-rim-light-\(state)"
            attachment.lifetime = .keepAlways
            add(attachment)
            let window = app.windows.firstMatch.frame, frame = field.frame
            let pixels = try XCTUnwrap(RimPixels(screen.image), "light \(state): the screenshot's pixels")
            let scale = Double(pixels.width) / Double(max(window.width, 1))
            return pixels.luma(Int(Double(frame.midX + frame.width * 0.35) * scale), Int(Double(frame.maxY - 6) * scale))
        }
        let rest = try fill("1-line-0-rest")
        send("scroll", ["screens": -0.02])
        pause(1.0)
        let tad = try fill("1-line-1-a-tad-up")
        send("scroll", ["screens": -1.6])
        pause(1.0)
        _ = try fill("1-line-2-far-up")
        send("bottom")
        pause(1.2)
        let back = try fill("1-line-3-back")
        XCTAssertGreaterThanOrEqual(rest, 200, "light: on the newest message the field is the light glass, fill \(Int(rest))")
        for (name, level) in [("a tad up", tad), ("back on the newest message", back)] {
            XCTAssertLessThanOrEqual(abs(level - rest), Self.steady, "light, \(name): the field's fill \(Int(level)) against \(Int(rest)) on the newest message")
        }
    }

    // MARK: Reading the rim

    /// The field's outer edges in pixels and its corner radius.
    private struct Shape {
        let left: Int, top: Int, right: Int, bottom: Int
        let radius: Double
        /// The field's height in points.
        let height: Double
    }

    private struct Reading {
        let state: String
        let shape: Shape
        /// Rim levels by place: `tl`, `tr`, `bl`, `br` corners at 25, 50 and 75 degrees from the
        /// side toward the top or bottom edge, `l`, `r` the sides' middles, `t` and `b` the edges.
        let rim: [String: Double]
        let fill: Double
        /// The brightest level along a line 5 pt above the field's top edge (the background, or a message).
        let above: Double

        /// The places no message is behind a few points up: the lower corners and the bottom edge.
        var lower: [String: Double] { rim.filter { $0.key.hasPrefix("bl") || $0.key.hasPrefix("br") || $0.key.hasPrefix("b-") } }

        var line: String {
            func list(_ prefix: String) -> String {
                rim.filter { $0.key.hasPrefix(prefix) }.sorted { $0.key < $1.key }.map { "\(Int($0.value.rounded()))" }.joined(separator: " ")
            }
            return String(format: "%@ height=%.0f fill=%.0f above=%.0f | tl %@ | tr %@ | bl %@ | br %@ | l %@ r %@ | top %@ | bottom %@",
                          state, shape.height, fill, above, list("tl"), list("tr"), list("bl"), list("br"), list("l-"), list("r-"), list("t-"), list("b-"))
        }
    }

    /// One screenshot's readings. `shape` nil: the field's edges are found in the pixels (the plain
    /// dark background is around the field); else the places of an earlier reading are read again.
    @MainActor
    private func read(_ state: String, shape known: Shape?, textView: CGRect) -> Reading? {
        let screen = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: screen)
        attachment.name = "composer-rim-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
        let window = app.windows.firstMatch.frame
        guard let pixels = RimPixels(screen.image), window.width > 0 else { return nil }
        let scale = Double(pixels.width) / Double(window.width)
        let shape: Shape
        if let known {
            shape = known
        } else {
            // From inside the field outward until the background (black) begins.
            let x = Int(Double(textView.midX) * scale), y = Int((Double(textView.minY) + 12) * scale)
            func edge(from start: (Int, Int), dx: Int, dy: Int) -> Int {
                var (px, py) = start
                while px > 0, py > 0, px < pixels.width - 1, py < pixels.height - 1, pixels.luma(px + dx, py + dy) > 8 {
                    px += dx
                    py += dy
                }
                return dx != 0 ? px : py
            }
            let top = edge(from: (x, y), dx: 0, dy: -1), bottom = edge(from: (x, y), dx: 0, dy: 1)
            let middle = (top + bottom) / 2
            let left = edge(from: (Int(Double(textView.minX) * scale), middle), dx: -1, dy: 0)
            let right = edge(from: (Int(Double(textView.maxX) * scale) - 4, middle), dx: 1, dy: 0)
            let height = Double(bottom - top + 1) / scale
            // `ConversationComposerView`: a 20 pt corner, or half the field's height when that is less.
            shape = Shape(left: left, top: top, right: right, bottom: bottom, radius: min(height / 2, 20) * scale, height: height)
        }
        // The brightest pixel within 4 of the edge, along the edge's normal.
        func rim(_ x: Double, _ y: Double, _ nx: Double, _ ny: Double) -> Double {
            (-4...4).map { pixels.luma(Int((x + nx * Double($0)).rounded()), Int((y + ny * Double($0)).rounded())) }.max() ?? 0
        }
        let (left, top, right, bottom, radius) = (Double(shape.left), Double(shape.top), Double(shape.right), Double(shape.bottom), shape.radius)
        var levels: [String: Double] = [:]
        for degrees in [25.0, 50.0, 75.0] {
            let c = cos(degrees * .pi / 180), s = sin(degrees * .pi / 180)
            let name = String(format: "%02.0f", degrees)
            levels["tl-\(name)"] = rim(left + radius - radius * c, top + radius - radius * s, -c, -s)
            levels["tr-\(name)"] = rim(right - radius + radius * c, top + radius - radius * s, c, -s)
            levels["bl-\(name)"] = rim(left + radius - radius * c, bottom - radius + radius * s, -c, s)
            levels["br-\(name)"] = rim(right - radius + radius * c, bottom - radius + radius * s, c, s)
        }
        let middle = (top + bottom) / 2
        levels["l-0"] = rim(left, middle, -1, 0)
        levels["r-0"] = rim(right, middle, 1, 0)
        for (index, share) in [0.3, 0.5, 0.7].enumerated() {
            let x = left + (right - left) * share
            levels["t-\(index)"] = rim(x, top, 0, -1)
            levels["b-\(index)"] = rim(x, bottom, 0, 1)
        }
        return Reading(state: state, shape: shape, rim: levels,
                       fill: pixels.luma(shape.left + Int(10 * scale), Int(middle)),
                       above: stride(from: 0.05, through: 0.95, by: 0.05)
                           .map { pixels.luma(Int(left + (right - left) * $0), shape.top - Int(5 * scale)) }.max() ?? 0)
    }
}

/// A screenshot's RGBA bytes, for Rec. 709 lumas (0-255).
private struct RimPixels {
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

    func luma(_ x: Int, _ y: Int) -> Double {
        let x = min(max(x, 0), width - 1), y = min(max(y, 0), height - 1)
        let i = (y * width + x) * 4
        return 0.2126 * Double(data[i]) + 0.7152 * Double(data[i + 1]) + 0.0722 * Double(data[i + 2])
    }
}
