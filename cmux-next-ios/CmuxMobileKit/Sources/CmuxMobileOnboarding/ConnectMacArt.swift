#if os(iOS)
import CmuxMobileDesign
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Connect your Mac's picture (Aziz 2026-12-14, chosen from four prototypes over the
/// laptop-and-phone line drawing): a field of terminal cells.
///
/// - Waiting: every `waitPeriod` a soft scan sweeps the field once (`pulseDuration`) and the
///   cursor lights with it, dimming in the gap: the page is looking for the Mac. Between scans
///   nothing moves, so `ConnectMacArtSchedule` draws no frames there.
/// - Ready: when a Mac allows the phone, the scan fades, the cmux prompt lights cell by cell
///   along its stroke in the app icon's gradient (each cell springs in), then the cursor; it
///   settles after `readyDuration`.
/// - Reduce Motion: no scan and no moment; the waiting field, then the lit prompt.
struct ConnectMacArt: View {
    /// Seconds into the current scan, or nil between scans (and when not waiting).
    var pulse: Double?
    /// Seconds since a Mac allowed the phone: nil while waiting, `.infinity` settled.
    var ready: Double?
    /// Reduce Motion: no scans, so the waiting cursor stays lit instead of keeping their beat.
    var still = false

    static let size = CGSize(width: 280, height: 150)
    /// The wait's rhythm: one scan of `pulseDuration` every `waitPeriod`.
    static let waitPeriod: TimeInterval = 2.4
    static let pulseDuration: TimeInterval = 1.5
    /// From a Mac allowing the phone until the picture is still.
    static let readyDuration: TimeInterval = 1.6

    static let cols = 25
    static let rows = 13
    private static let cell: CGFloat = 8
    private static let pitch: CGFloat = 11

    /// The prompt's chevron in grid cells, two wide, in stroke order from its top end round to
    /// its bottom end.
    static let prompt: [(col: Int, row: Int)] = (0...10).flatMap { r -> [(col: Int, row: Int)] in
        let d = 5 - abs(r - 5)
        return [(col: 6 + d, row: 1 + r), (col: 7 + d, row: 1 + r)]
    }
    /// The cursor: five cells on the chevron's bottom row.
    static let cursor: [(col: Int, row: Int)] = (14...18).map { (col: $0, row: 11) }

    /// How lit prompt cell `index` is, `ready` seconds after a Mac allowed the phone: the cells
    /// light one after another along the stroke over 0.1...1.15 s, each over 0.25 s.
    static func promptLight(_ index: Int, ready: Double?) -> Double {
        guard let ready else { return 0 }
        if ready.isInfinite { return 1 }
        let start = promptStart(index)
        return IntroEase.seg(ready, start, start + 0.25)
    }

    static func promptStart(_ index: Int) -> Double { 0.1 + Double(index) / Double(prompt.count) * 0.8 }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Canvas { context, size in
            let w = CGFloat(Self.cols - 1) * Self.pitch + Self.cell
            let h = CGFloat(Self.rows - 1) * Self.pitch + Self.cell
            draw(&context, origin: CGPoint(x: (size.width - w) / 2, y: (size.height - h) / 2))
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .accessibilityHidden(true)
    }

    private func rect(_ c: Int, _ r: Int, origin o: CGPoint, scale: CGFloat = 1) -> CGRect {
        let s = Self.cell * scale
        return CGRect(x: o.x + CGFloat(c) * Self.pitch + (Self.cell - s) / 2,
                      y: o.y + CGFloat(r) * Self.pitch + (Self.cell - s) / 2, width: s, height: s)
    }

    private func draw(_ context: inout GraphicsContext, origin o: CGPoint) {
        typealias E = IntroEase
        let dark = colorScheme == .dark
        let ink = theme.colors.label.color
        let base = dark ? 0.09 : 0.055
        let scanFade = 1 - (ready.map { $0.isInfinite ? 1 : E.seg($0, 0, 0.5) } ?? 0)
        // The scan's crest, across the field's diagonal (0 at the top left, 1 at the bottom right).
        let crestAt: Double? = pulse.map { -0.25 + 1.5 * E.inOut(E.seg($0, 0, Self.pulseDuration)) }

        // A cell of the field: the scan's crest where it passes, fading toward the edges so the
        // field has no hard border.
        func field(_ c: Int, _ r: Int) -> Double {
            var a = base
            if let crestAt, scanFade > 0 {
                let d = Double(c) / Double(Self.cols - 1) * 0.8 + Double(r) / Double(Self.rows - 1) * 0.2
                let x = (d - crestAt) / 0.07
                a += exp(-x * x) * (dark ? 0.2 : 0.12) * scanFade
            }
            let ex = abs(Double(c) - Double(Self.cols - 1) / 2) / (Double(Self.cols - 1) / 2)
            let ey = abs(Double(r) - Double(Self.rows - 1) / 2) / (Double(Self.rows - 1) / 2)
            return a * (1 - 0.75 * pow(max(ex, ey), 2.2))
        }

        let lit = Set((Self.prompt + Self.cursor).map { $0.col * 100 + $0.row })
        for c in 0..<Self.cols {
            for r in 0..<Self.rows where !lit.contains(c * 100 + r) {
                context.fill(Path(roundedRect: rect(c, r, origin: o), cornerRadius: 2), with: .color(ink.opacity(field(c, r))))
            }
        }

        // The prompt: part of the field while waiting, lighting along its stroke when the Mac
        // allows the phone, each cell springing to size.
        for (i, p) in Self.prompt.enumerated() {
            let on = Self.promptLight(i, ready: ready)
            if on < 1 {
                context.fill(Path(roundedRect: rect(p.col, p.row, origin: o), cornerRadius: 2),
                             with: .color(ink.opacity(field(p.col, p.row) * (1 - on))))
            }
            guard on > 0 else { continue }
            let pop = ready.map { $0.isInfinite ? 1 : E.spring($0 - Self.promptStart(i), duration: 0.45, bounce: 0.35) } ?? 0
            context.drawLayer { layer in
                layer.opacity = on
                if dark { layer.addFilter(.shadow(color: Self.blue.opacity(0.55), radius: 5)) }
                layer.fill(Path(roundedRect: rect(p.col, p.row, origin: o, scale: CGFloat(pop)), cornerRadius: 2),
                           with: .color(Self.gradient(at: Double(p.col - 6) / 6)))
            }
        }

        // The cursor: lit with each scan and dim between them while waiting (steady when still),
        // then lit for good once the prompt is.
        let cursorLit: Double = {
            if let ready { return ready.isInfinite ? 1 : 0.55 + 0.45 * E.seg(ready, 1.0, 1.3) }
            return pulse != nil || still ? 0.75 : 0
        }()
        for (i, p) in Self.cursor.enumerated() {
            let shape = Path(roundedRect: rect(p.col, p.row, origin: o), cornerRadius: 2)
            if cursorLit > 0 {
                context.fill(shape, with: .color(Self.gradient(at: 0.5 + Double(i) / Double(Self.cursor.count) * 0.5).opacity(cursorLit)))
            } else {
                context.fill(shape, with: .color(ink.opacity(base * 2.4)))
            }
        }
    }

    // MARK: The app icon's gradient

    static let blue = Color(hex: "#2AA0F9")

    /// The icon's gradient at `f` (0 cyan #06CDFE, 0.5 blue #2AA0F9, 1 indigo #5170F3).
    static func gradient(at f: Double) -> Color {
        let stops: [(Double, Double, Double)] = [(0x06, 0xCD, 0xFE), (0x2A, 0xA0, 0xF9), (0x51, 0x70, 0xF3)]
        let x = IntroEase.clamp(f) * 2
        let i = min(Int(x), 1)
        let u = x - Double(i)
        let a = stops[i], b = stops[i + 1]
        return Color(red: (a.0 + (b.0 - a.0) * u) / 255, green: (a.1 + (b.1 - a.1) * u) / 255, blue: (a.2 + (b.2 - a.2) * u) / 255)
    }
}
#endif
