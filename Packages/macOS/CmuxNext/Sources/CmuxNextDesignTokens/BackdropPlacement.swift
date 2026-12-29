public import CoreGraphics
import Foundation

/// Where one background picture lies in its window or pane (`appearance.backgroundPlacement`,
/// Leo 2026-11-22: "we also want people to be able to reposition the images easily").
///
/// The math is Rust's (`cmux-config` `backdrop_placement`, the spec and its tests); this is its
/// mirror for drawing, because the art layer lays out on every resize and a call through the app
/// FFI per frame buys nothing. `BackdropPlacementTests` checks it against the table the Rust tests
/// write (`cmux-tui/crates/cmux-config/tests/fixtures/backdrop-placement-cases.json`).
///
/// Rects here use a top-left origin, y growing down, like the Rust and the web; ``layerFrame(image:in:)``
/// flips them for a bottom-left layer.
public nonisolated struct BackdropPlacement: Equatable, Sendable {
    public enum Mode: String, CaseIterable, Sendable {
        /// Cover the view, keeping the aspect ratio: today's look.
        case fill
        /// Show the whole picture.
        case fit
        /// The picture at its own size.
        case center
        /// Cover the view, ignoring the aspect ratio.
        case stretch
    }

    public static let zoomRange: ClosedRange<Double> = 1...4

    public var mode: Mode
    /// 0 (left) to 1 (right).
    public var x: Double
    /// 0 (top) to 1 (bottom).
    public var y: Double
    /// 1 to 4.
    public var zoom: Double

    /// Clamps the anchor to 0...1 and the zoom to ``zoomRange`` (NaN is the default).
    public init(mode: Mode = .fill, x: Double = 0.5, y: Double = 0.5, zoom: Double = 1) {
        self.mode = mode
        self.x = x.isNaN ? 0.5 : min(max(x, 0), 1)
        self.y = y.isNaN ? 0.5 : min(max(y, 0), 1)
        self.zoom = zoom.isNaN ? 1 : min(max(zoom, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
    }

    /// Unset: the picture fills the view, centered (Core Animation's `resizeAspectFill`).
    public static let centeredFill = Self()

    /// Whether this draws exactly as an unset placement does.
    public var isCenteredFill: Bool { self == .centeredFill }

    /// Reads one placement text (`fill`, `fit 0.25 0.5`, `fill 0.3 0.7 2`); out-of-range values
    /// are refused (Rust `Placement::parse`).
    public init?(text: String) {
        let utf8 = text.utf8
        var i = utf8.startIndex
        var token0: Substring?
        var token1: Substring?
        var token2: Substring?
        var token3: Substring?
        var count = 0
        var hasNonASCII = false

        @inline(__always) func isSpace(_ b: UInt8) -> Bool { b == 0x20 || (b >= 0x09 && b <= 0x0D) }

        while i < utf8.endIndex {
            while i < utf8.endIndex {
                let b = utf8[i]
                if isSpace(b) { utf8.formIndex(after: &i) }
                else if b >= 0x80 { hasNonASCII = true; break }
                else { break }
            }
            if hasNonASCII { break }
            if i == utf8.endIndex { break }
            let start = i
            while i < utf8.endIndex {
                let b = utf8[i]
                if isSpace(b) { break }
                if b >= 0x80 { hasNonASCII = true; break }
                utf8.formIndex(after: &i)
            }
            if hasNonASCII { break }
            let tok = text[start..<i]
            switch count {
            case 0: token0 = tok
            case 1: token1 = tok
            case 2: token2 = tok
            case 3: token3 = tok
            default: return nil
            }
            count += 1
        }

        if hasNonASCII {
            let parts = text.split(whereSeparator: \.isWhitespace)
            count = parts.count
            guard count == 1 || count == 3 || count == 4 else { return nil }
            token0 = parts[0]
            if count >= 3 { token1 = parts[1]; token2 = parts[2] }
            if count == 4 { token3 = parts[3] }
        }

        guard let first = token0, let mode = Self.parseMode(first) else { return nil }
        // Decimal only, as Rust's `f64` reads: Swift's `Double` also takes hex (`0x1p0`), which Rust refuses.
        func number(_ part: Substring) -> Double? {
            guard !part.isEmpty else { return nil }
            for b in part.utf8 {
                let ok = (b >= 0x30 && b <= 0x39) || b == 0x2B || b == 0x2D || b == 0x2E || b == 0x65 || b == 0x45
                if !ok { return nil }
            }
            guard let v = Double(part), v.isFinite else { return nil }
            return v
        }
        func unit(_ part: Substring) -> Double? { number(part).flatMap { ($0 >= 0 && $0 <= 1) ? $0 : nil } }
        switch count {
        case 1: self.init(mode: mode)
        case 3:
            guard let t1 = token1, let t2 = token2, let x = unit(t1), let y = unit(t2) else { return nil }
            self.init(mode: mode, x: x, y: y)
        case 4:
            guard let t1 = token1, let t2 = token2, let t3 = token3,
                  let x = unit(t1), let y = unit(t2),
                  let zoom = number(t3), Self.zoomRange.contains(zoom) else { return nil }
            self.init(mode: mode, x: x, y: y, zoom: zoom)
        default: return nil
        }
    }

    /// The shortest text that reads back the same (Rust `Placement::to_text`).
    public var text: String {
        var out = mode.rawValue
        if x != 0.5 || y != 0.5 || zoom != 1 {
            out.reserveCapacity(24)
            out.append(" ")
            Self.appendFormatted3(x, to: &out)
            out.append(" ")
            Self.appendFormatted3(y, to: &out)
        }
        if zoom != 1 {
            out.append(" ")
            Self.appendFormatted3(zoom, to: &out)
        }
        return out
    }

    /// Where the whole picture is drawn in a `view`-sized view (top-left origin); it may run past
    /// the edges. Nil when either has no area (Rust `placement_rect`).
    public func rect(image: CGSize, view: CGSize) -> CGRect? {
        func positive(_ value: CGFloat) -> Bool { value.isFinite && value > 0 }
        guard positive(image.width), positive(image.height), positive(view.width), positive(view.height) else { return nil }
        var size: CGSize
        switch mode {
        case .fill, .fit:
            let sx = view.width / image.width
            let sy = view.height / image.height
            let scale = mode == .fill ? max(sx, sy) : min(sx, sy)
            size = CGSize(width: image.width * scale, height: image.height * scale)
        case .center: size = image
        case .stretch: size = view
        }
        size = CGSize(width: size.width * zoom, height: size.height * zoom)
        return CGRect(x: (view.width - size.width) * x, y: (view.height - size.height) * y,
                      width: size.width, height: size.height)
    }

    /// The part of the view the picture covers and the part of the picture drawn there (unit,
    /// top-left origin); nil when it misses the view (Rust `visible`).
    public func visible(image: CGSize, view: CGSize) -> (frame: CGRect, contents: CGRect)? {
        guard let drawn = rect(image: image, view: view) else { return nil }
        let frame = drawn.intersection(CGRect(origin: .zero, size: view))
        guard !frame.isNull, frame.width > 0, frame.height > 0 else { return nil }
        let contents = CGRect(x: (frame.minX - drawn.minX) / drawn.width, y: (frame.minY - drawn.minY) / drawn.height,
                              width: frame.width / drawn.width, height: frame.height / drawn.height)
        return (frame, contents)
    }

    /// The art layer's frame and `contentsRect` in a bottom-left `bounds` (an unflipped AppKit
    /// view's layer, whose unit space starts at the bottom-left too).
    public func layerFrame(image: CGSize, in bounds: CGRect) -> (frame: CGRect, contentsRect: CGRect)? {
        guard let shown = visible(image: image, view: bounds.size) else { return nil }
        let frame = CGRect(x: bounds.minX + shown.frame.minX, y: bounds.maxY - shown.frame.maxY,
                           width: shown.frame.width, height: shown.frame.height)
        let contents = CGRect(x: shown.contents.minX, y: 1 - shown.contents.maxY,
                              width: shown.contents.width, height: shown.contents.height)
        return (frame, contents)
    }

    /// The whole drawn picture in a bottom-left `bounds` (the glass lens's image rect).
    public func drawnFrame(image: CGSize, in bounds: CGRect) -> CGRect? {
        guard let drawn = rect(image: image, view: bounds.size) else { return nil }
        return CGRect(x: bounds.minX + drawn.minX, y: bounds.maxY - drawn.maxY, width: drawn.width, height: drawn.height)
    }

    /// The placement after the picture is dragged `dx`, `dy` points (right and down positive):
    /// it follows the pointer until an edge would show (Rust `dragged`).
    public func dragged(image: CGSize, view: CGSize, dx: Double, dy: Double) -> Self {
        guard let drawn = rect(image: image, view: view) else { return self }
        func step(_ anchor: Double, _ delta: Double, _ room: Double) -> Double {
            abs(room) < 1e-9 ? anchor : min(max(anchor + delta / room, 0), 1)
        }
        return Self(mode: mode, x: step(x, dx, Double(view.width - drawn.width)),
                    y: step(y, dy, Double(view.height - drawn.height)), zoom: zoom)
    }

    /// This placement zoomed by `factor` (a pinch's magnification step, or a scroll's), clamped.
    public func zoomed(by factor: Double) -> Self {
        Self(mode: mode, x: x, y: y, zoom: zoom * factor)
    }

    /// The placements `appearance.backgroundPlacement` holds, by picture id; entries that do not
    /// read are left out.
    public static func map(_ raw: [String: String]) -> [String: Self] {
        var out: [String: Self] = [:]
        out.reserveCapacity(raw.count)
        for (id, text) in raw where !Self.isBlank(id) {
            if let placement = Self(text: text) { out[id] = placement }
        }
        return out
    }

    /// The id `appearance.backgroundPlacement` keys a shown picture by (Rust `placement_key`): a
    /// dynamic wallpaper's moment (`system:PATH|frame:N|dark`) is its file, so a placement stays
    /// as its frames change; a Light and Dark pair, a mode, a shuffle, `none` or an empty id is
    /// no one picture (nil). Any other id is its own key.
    public static func key(picture id: String) -> String? {
        let id = Self.trimWhitespacesAndNewlines(id)
        guard !id.isEmpty, id != "none", id != "daily", id != "appearance", id != "schedule",
              !id.hasPrefix("folder:"), !id.hasPrefix("appearance:") else { return nil }
        guard id.hasPrefix("system:"), let cut = Self.lastIndexOfFrameTag(in: id) else { return id }
        let sysEnd = id.utf8.index(id.startIndex, offsetBy: 7)
        guard cut >= sysEnd else { return id }
        let momentStart = id.utf8.index(cut, offsetBy: 7)
        let moment = id[momentStart...]
        let frame: Substring
        if moment.hasSuffix("|light") {
            frame = moment[..<moment.utf8.index(moment.endIndex, offsetBy: -6)]
        } else if moment.hasSuffix("|dark") {
            frame = moment[..<moment.utf8.index(moment.endIndex, offsetBy: -5)]
        } else {
            return id
        }
        guard !frame.isEmpty, frame.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return id }
        return String(id[..<cut])
    }

    private static func parseMode(_ token: Substring) -> Mode? {
        switch token {
        case "fill": .fill
        case "fit": .fit
        case "center": .center
        case "stretch": .stretch
        default: nil
        }
    }

    private static func appendFormatted3(_ value: Double, to out: inout String) {
        let scaled = value * 1000.0
        let frac = scaled - floor(scaled)
        if value.isFinite && value >= 0 && value <= 1_000_000 && abs(frac - 0.5) > 1e-7 {
            let rounded = Int(scaled.rounded(.toNearestOrEven))
            let whole = rounded / 1000
            let rem = rounded % 1000
            out.append(String(whole))
            if rem != 0 {
                let d0 = UInt8(48 + rem / 100)
                let d1 = UInt8(48 + (rem / 10) % 10)
                let d2 = UInt8(48 + rem % 10)
                if d2 != 48 {
                    out.append(String(unsafeUninitializedCapacity: 4) { buf in
                        buf[0] = 0x2E; buf[1] = d0; buf[2] = d1; buf[3] = d2; return 4
                    })
                } else if d1 != 48 {
                    out.append(String(unsafeUninitializedCapacity: 3) { buf in
                        buf[0] = 0x2E; buf[1] = d0; buf[2] = d1; return 3
                    })
                } else {
                    out.append(String(unsafeUninitializedCapacity: 2) { buf in
                        buf[0] = 0x2E; buf[1] = d0; return 2
                    })
                }
            }
            return
        }
        var text = String(format: "%.3f", value)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        out.append(text == "-0" ? "0" : text)
    }

    private static func isBlank(_ text: String) -> Bool {
        for b in text.utf8 {
            if b >= 0x80 { return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if !(b == 0x20 || (b >= 0x09 && b <= 0x0D)) { return false }
        }
        return true
    }

    private static func trimWhitespacesAndNewlines(_ text: String) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end {
            let b = utf8[start]
            if b == 0x20 || (b >= 0x09 && b <= 0x0D) { utf8.formIndex(after: &start) }
            else if b >= 0x80 { return text.trimmingCharacters(in: .whitespacesAndNewlines) }
            else { break }
        }
        while end > start {
            let prev = utf8.index(before: end)
            let b = utf8[prev]
            if b == 0x20 || (b >= 0x09 && b <= 0x0D) { end = prev }
            else if b >= 0x80 { return String(text[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines) }
            else { break }
        }
        return start == utf8.startIndex && end == utf8.endIndex ? text : String(text[start..<end])
    }

    private static func lastIndexOfFrameTag(in text: String) -> String.UTF8View.Index? {
        let utf8 = text.utf8
        guard utf8.count >= 7 else { return nil }
        var remaining = utf8.count - 6
        var i = utf8.index(utf8.endIndex, offsetBy: -7)
        while remaining > 0 {
            remaining -= 1
            if utf8[i] == 0x7C {
                var j = utf8.index(after: i)
                if utf8[j] == 0x66 {
                    utf8.formIndex(after: &j)
                    if utf8[j] == 0x72 {
                        utf8.formIndex(after: &j)
                        if utf8[j] == 0x61 {
                            utf8.formIndex(after: &j)
                            if utf8[j] == 0x6D {
                                utf8.formIndex(after: &j)
                                if utf8[j] == 0x65 {
                                    utf8.formIndex(after: &j)
                                    if utf8[j] == 0x3A { return i }
                                }
                            }
                        }
                    }
                }
            }
            if remaining > 0 { utf8.formIndex(before: &i) }
        }
        return nil
    }
}
