#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI

private let theme = CmuxMobileTheme.standard

/// Which picture Connect your Mac draws (`devswitch.onboarding.mac-art`). `line` is the
/// laptop-and-phone drawing it had (`WelcomeArt`); the others are `ConnectMacArt`.
public enum ConnectMacArtStyle: String, CaseIterable, Identifiable, Sendable {
    case mirror, bridge, beacon, cells, line

    public var id: String { rawValue }

    public static func current(in defaults: UserDefaults = .standard) -> ConnectMacArtStyle {
        ConnectMacArtStyle(rawValue: DevSwitch.onboardingMacArt.current(in: defaults)) ?? .mirror
    }

    /// Seconds from the Mac allowing the phone until the picture is still again.
    var readyDuration: Double {
        switch self {
        case .mirror: 1.5
        case .bridge: 1.3
        case .beacon: 1.2
        case .cells: 1.6
        case .line: WelcomeArt.introDuration - WelcomeArt.rideStart
        }
    }
}

/// Connect your Mac's picture in one of the prototype styles (Aziz 2026-12-14). Each has a waiting
/// state that loops gently while no Mac has allowed the phone, a short moment when one does, and
/// a still ready state. Reduce Motion draws the waiting and ready states still, with no loop.
///
/// The clock: `since` is when the page appeared (the waiting loop), `readyAt` when a Mac allowed
/// the phone (nil with `ready` means it was ready when the page opened: drawn settled).
public struct ConnectMacArt: View {
    public var style: ConnectMacArtStyle
    public var ready: Bool
    public var readyAt: Date?
    public var since: Date
    /// The Mac that allowed the phone, or the one asked (Beacon shows it).
    public var macName: String?

    public init(style: ConnectMacArtStyle, ready: Bool, readyAt: Date?, since: Date, macName: String?) {
        self.style = style
        self.ready = ready
        self.readyAt = readyAt
        self.since = since
        self.macName = macName
    }

    /// The drawing's box: every style fits it.
    static let size = CGSize(width: 280, height: 168)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The ready moment has played: the clock stops.
    @State private var settled = false

    public var body: some View {
        let still = reduceMotion
        TimelineView(.animation(minimumInterval: 1.0 / 60, paused: still || settled)) { context in
            let t = still ? 0 : context.date.timeIntervalSince(since)
            let r: Double? = {
                guard ready else { return nil }
                guard let readyAt, !still else { return .infinity }
                return context.date.timeIntervalSince(readyAt)
            }()
            let clock = ArtClock(t: t, r: r, still: still)
            Group {
                switch style {
                case .mirror: MirrorArt(clock: clock)
                case .bridge: BridgeArt(clock: clock)
                case .beacon: BeaconArt(clock: clock, macName: macName)
                case .cells: CellsArt(clock: clock)
                case .line: EmptyView()
                }
            }
            .frame(width: Self.size.width, height: Self.size.height)
        }
        .accessibilityHidden(true)
        .task(id: TaskKey(ready: ready, readyAt: readyAt)) {
            // Stops the clock once the ready moment has played: a bounded animation length, not sync.
            settled = false
            guard ready else { return }
            if let readyAt {
                let left = style.readyDuration + 0.1 - Date.now.timeIntervalSince(readyAt)
                if left > 0 { try? await Task.sleep(for: .seconds(left)) }
            }
            if !Task.isCancelled { settled = true }
        }
    }

    private struct TaskKey: Equatable {
        var ready: Bool
        var readyAt: Date?
    }
}

/// What every style draws from: seconds since the page appeared (`t`), seconds since a Mac
/// allowed the phone (`r`: nil while waiting, `.infinity` settled), and Reduce Motion (`still`).
struct ArtClock {
    var t: Double
    var r: Double?
    var still: Bool

    var isReady: Bool { r != nil }
    /// Progress through the ready moment's window `a...b` (0 while waiting, 1 settled).
    func ready(_ a: Double, _ b: Double) -> Double {
        guard let r else { return 0 }
        return r.isInfinite ? 1 : IntroEase.seg(r, a, b)
    }
}

/// The app icon's gradient and the drawing helpers every style shares.
enum ArtInk {
    static let cyan = Color(hex: "#06CDFE")
    static let blue = Color(hex: "#2AA0F9")
    static let indigo = Color(hex: "#5170F3")
    static let gradient = Gradient(colors: [cyan, blue, indigo])

    /// The gradient's color at `f` (0 cyan ... 1 indigo).
    static func color(at f: Double) -> Color {
        let stops: [(Double, Double, Double)] = [(0x06, 0xCD, 0xFE), (0x2A, 0xA0, 0xF9), (0x51, 0x70, 0xF3)]
        let x = IntroEase.clamp(f) * 2
        let i = min(Int(x), 1)
        let u = x - Double(i)
        let a = stops[i], b = stops[i + 1]
        return Color(red: (a.0 + (b.0 - a.0) * u) / 255, green: (a.1 + (b.1 - a.1) * u) / 255, blue: (a.2 + (b.2 - a.2) * u) / 255)
    }

    static func linear(_ from: CGPoint, _ to: CGPoint) -> GraphicsContext.Shading {
        .linearGradient(gradient, startPoint: from, endPoint: to)
    }
}

// MARK: - A · Mirror

/// A cmux window on the Mac, its terminal typing, and the phone in front of it showing the
/// same lines wrapped to its width. Waiting: the phone's lines are a faint outline. Ready: they
/// arrive line by line, the phone's edge takes the icon's gradient, and its glow beats once.
private struct MirrorArt: View {
    let clock: ArtClock
    @Environment(\.colorScheme) private var colorScheme

    private static let window = CGRect(x: 6, y: 8, width: 214, height: 140)
    private static let phone = CGRect(x: 190, y: 30, width: 78, height: 134)

    /// The terminal's lines: a prompt and command, output, a passing check, the next prompt.
    private enum Kind { case command, output, check, cursor }
    private static let lines: [(Kind, CGFloat)] = [
        (.command, 70), (.output, 128), (.output, 96), (.check, 78), (.cursor, 0),
    ]
    /// The waiting loop: the lines type in, hold, fade, and type again.
    private static let loop: Double = 5.2

    /// Room past the box on every side, so the window's and phone's shadows fade out instead of
    /// stopping at the box's edge.
    private static let bleed: CGFloat = 32

    var body: some View {
        Canvas { context, _ in
            context.translateBy(x: Self.bleed, y: Self.bleed)
            draw(&context)
        }
        .padding(-Self.bleed)
    }

    private func draw(_ context: inout GraphicsContext) {
        typealias E = IntroEase
        let dark = colorScheme == .dark
        let ink = theme.colors.label.color
        let surface = theme.colors.surface.color
        let w = Self.window

        // The Mac's window: a raised card with its title bar.
        let windowShape = Path(roundedRect: w, cornerRadius: 13, style: .continuous)
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: .black.opacity(dark ? 0.5 : 0.10), radius: dark ? 18 : 14, y: 8))
            layer.fill(windowShape, with: .color(surface))
        }
        context.stroke(windowShape, with: .color(ink.opacity(dark ? 0.14 : 0.09)), lineWidth: 1)
        for i in 0..<3 {
            let c = CGPoint(x: w.minX + 15 + CGFloat(i) * 11, y: w.minY + 12)
            context.fill(Path(ellipseIn: CGRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7)), with: .color(ink.opacity(0.16)))
        }
        context.fill(Path(roundedRect: CGRect(x: w.midX - 22, y: w.minY + 10, width: 44, height: 4), cornerRadius: 2),
                     with: .color(ink.opacity(0.10)))
        var rule = Path()
        rule.move(to: CGPoint(x: w.minX, y: w.minY + 24))
        rule.addLine(to: CGPoint(x: w.maxX, y: w.minY + 24))
        context.stroke(rule, with: .color(ink.opacity(0.06)), lineWidth: 1)

        // The Mac's lines type in (the loop while waiting; all of them once a Mac allowed the phone).
        let u = clock.still ? Self.loop * 0.6 : clock.t.truncatingRemainder(dividingBy: Self.loop)
        let fadeOut = clock.isReady ? 0 : E.seg(u, 4.5, 4.9)
        let blink = clock.still || (clock.r?.isInfinite ?? false) || Int(clock.t * 1.8) % 2 == 0
        for (i, line) in Self.lines.enumerated() {
            let start = 0.3 + Double(i) * 0.42
            var grow = E.out(E.seg(u, start, start + 0.32))
            if clock.isReady { grow = max(grow, E.out(clock.ready(0, 0.25))) }
            let origin = CGPoint(x: w.minX + 18, y: w.minY + 42 + CGFloat(i) * 19)
            drawLine(&context, line, at: origin, scale: 1, grow: grow, opacity: 1 - fadeOut, blink: blink, ghost: false)
        }

        // The phone, in front of the window's corner.
        let p = Self.phone
        let phoneShape = Path(roundedRect: p, cornerRadius: 18, style: .continuous)
        let link = clock.ready(0.15, 0.7)
        let beat = clock.r.map { $0.isInfinite ? 0 : sin(.pi * E.seg($0, 0.5, 1.3)) } ?? 0
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: .black.opacity(dark ? 0.6 : 0.14), radius: 16, y: 8))
            if beat > 0 { layer.addFilter(.shadow(color: ArtInk.blue.opacity((dark ? 0.7 : 0.45) * beat), radius: 14)) }
            layer.fill(phoneShape, with: .color(theme.colors.bg.color))
        }
        context.stroke(phoneShape, with: .color(ink.opacity(dark ? 0.22 : 0.14)), lineWidth: 1.5)
        if link > 0 {
            context.drawLayer { layer in
                layer.opacity = link
                layer.stroke(phoneShape, with: ArtInk.linear(CGPoint(x: p.minX, y: p.minY), CGPoint(x: p.maxX, y: p.maxY)), lineWidth: 1.5)
            }
        }
        context.fill(Path(roundedRect: CGRect(x: p.midX - 12, y: p.minY + 8, width: 24, height: 7), cornerRadius: 3.5),
                     with: .color(ink.opacity(dark ? 0.9 : 0.85)))

        // The same lines on the phone, wrapped to its width: an outline while waiting,
        // arriving one by one when a Mac allows the phone.
        let breathe = clock.still ? 0.5 : 0.5 + 0.5 * sin(clock.t * 2.2)
        var row = 0
        for (i, line) in Self.lines.enumerated() {
            for piece in Self.wrap(line) {
                let origin = CGPoint(x: p.minX + 10, y: p.minY + 30 + CGFloat(row) * 13.5)
                let arrive = clock.ready(0.12 + Double(row) * 0.09, 0.42 + Double(row) * 0.09)
                if arrive < 1 {
                    drawLine(&context, piece, at: origin, scale: 0.62, grow: 1, opacity: (0.45 + 0.35 * breathe) * (1 - arrive),
                             blink: true, ghost: true)
                }
                if arrive > 0 {
                    let rise = clock.still ? 0 : (1 - E.out(arrive)) * 4
                    drawLine(&context, piece, at: CGPoint(x: origin.x, y: origin.y + rise), scale: 0.62, grow: 1,
                             opacity: arrive, blink: i < Self.lines.count - 1 || blink, ghost: false)
                }
                row += 1
            }
        }
    }

    /// A Mac line split to fit the phone: lines wider than it continue on the next row.
    private static func wrap(_ line: (Kind, CGFloat)) -> [(Kind, CGFloat)] {
        let room: CGFloat = 92 // in Mac points (the phone draws at 0.62)
        guard line.1 > room else { return [line] }
        return [(line.0, room), (.output, line.1 - room)]
    }

    private func drawLine(_ context: inout GraphicsContext, _ line: (Kind, CGFloat), at o: CGPoint, scale s: CGFloat,
                          grow: Double, opacity: Double, blink: Bool, ghost: Bool) {
        guard grow > 0, opacity > 0 else { return }
        let ink = theme.colors.label.color
        let h: CGFloat = 6 * s
        context.drawLayer { layer in
            layer.opacity = opacity
            let text = ghost ? ink.opacity(colorScheme == .dark ? 0.13 : 0.09) : ink.opacity(colorScheme == .dark ? 0.26 : 0.17)
            switch line.0 {
            case .command, .cursor:
                var chevron = Path()
                chevron.move(to: CGPoint(x: o.x, y: o.y - 4 * s))
                chevron.addLine(to: CGPoint(x: o.x + 5 * s, y: o.y))
                chevron.addLine(to: CGPoint(x: o.x, y: o.y + 4 * s))
                let shading: GraphicsContext.Shading = ghost ? .color(text) : ArtInk.linear(o, CGPoint(x: o.x + 80 * s, y: o.y))
                layer.stroke(chevron, with: shading, style: StrokeStyle(lineWidth: 1.9 * s, lineCap: .round, lineJoin: .round))
                if line.0 == .command {
                    let bar = CGRect(x: o.x + 11 * s, y: o.y - h / 2, width: line.1 * s * CGFloat(grow), height: h)
                    layer.fill(Path(roundedRect: bar, cornerRadius: h / 2), with: ghost ? .color(text) : .color(ink.opacity(0.62)))
                } else if blink {
                    let cursor = CGRect(x: o.x + 11 * s, y: o.y - 5 * s, width: 6 * s, height: 10 * s)
                    layer.fill(Path(roundedRect: cursor, cornerRadius: 1.2 * s), with: ghost ? .color(text) : .color(ArtInk.blue.opacity(0.85)))
                }
            case .output:
                let bar = CGRect(x: o.x + 11 * s, y: o.y - h / 2, width: line.1 * s * CGFloat(grow), height: h)
                layer.fill(Path(roundedRect: bar, cornerRadius: h / 2), with: .color(text))
            case .check:
                let dot = CGRect(x: o.x - 0.5 * s, y: o.y - 3.5 * s, width: 7 * s, height: 7 * s)
                layer.fill(Path(ellipseIn: dot), with: .color(ghost ? text : theme.colors.success.color))
                let bar = CGRect(x: o.x + 11 * s, y: o.y - h / 2, width: line.1 * s * CGFloat(grow), height: h)
                layer.fill(Path(roundedRect: bar, cornerRadius: h / 2), with: .color(text))
            }
        }
    }
}

// MARK: - B · Bridge

/// Three tiles: the Mac, cmux in the middle, the iPhone. Waiting: the phone's side already flows
/// into cmux, the Mac's side is a faint dotted line and the Mac tile is dimmed. Ready: the Mac's
/// side fills toward the Mac, the tile lights, and a check settles on its corner.
private struct BridgeArt: View {
    let clock: ArtClock
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let lit = clock.ready(0.25, 0.8)
        let check = clock.r.map { $0.isInfinite ? 1 : IntroEase.spring($0 - 0.7, duration: 0.5, bounce: 0.3) } ?? 0
        HStack(spacing: 0) {
            tile(symbol: "laptopcomputer", size: 60)
                .opacity(0.45 + 0.55 * lit)
                .overlay(alignment: .topTrailing) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, theme.colors.success.color)
                        .background(Circle().fill(theme.colors.bg.color).padding(-2))
                        .scaleEffect(check)
                        .opacity(min(check * 2, 1))
                        .offset(x: 7, y: -7)
                }
            connector(flowsTo: .leading, fill: clock.ready(0.0, 0.55), live: clock.isReady)
            hub
            connector(flowsTo: .leading, fill: 1, live: true)
            tile(symbol: "iphone", size: 60)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var hub: some View {
        let dark = colorScheme == .dark
        let pulse = clock.still || clock.isReady ? 0 : (0.5 + 0.5 * sin(clock.t * 2.6))
        let beat = clock.r.map { $0.isInfinite ? 0 : sin(.pi * IntroEase.seg($0, 0.4, 1.1)) } ?? 0
        return RoundedRectangle(cornerRadius: 21, style: .continuous)
            .fill(LinearGradient(gradient: ArtInk.gradient, startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: 76, height: 76)
            .overlay(CmuxMark().fill(.white).frame(width: 26, height: 34).offset(x: 2))
            .overlay(RoundedRectangle(cornerRadius: 21, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1))
            .shadow(color: ArtInk.blue.opacity((dark ? 0.45 : 0.30) * (0.6 + 0.4 * pulse + 0.8 * beat)), radius: 14 + 8 * beat, y: 6)
            .scaleEffect(1 + 0.05 * beat)
    }

    private func tile(symbol: String, size: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 17, style: .continuous)
            .fill(theme.colors.surface.color)
            .frame(width: size, height: size)
            .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous)
                .strokeBorder(theme.colors.label.color.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 1))
            .overlay(Image(systemName: symbol).font(.system(size: 24, weight: .regular)).foregroundStyle(theme.colors.label.color))
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.4 : 0.08), radius: 10, y: 5)
    }

    /// Seven dots between two tiles; a bright run travels along them toward `flowsTo` while `live`.
    /// `fill` lights them from the hub outward (the Mac's side, when the Mac allows the phone).
    private func connector(flowsTo: HorizontalEdge, fill: Double, live: Bool) -> some View {
        Canvas { context, size in
            let n = 7
            let gap = size.width / CGFloat(n)
            for i in 0..<n {
                let x = gap * (CGFloat(i) + 0.5)
                // 0 at the hub's side (right end, for both connectors drawn left of a tile pair's hub).
                let fromHub = Double(n - 1 - i) / Double(n - 1)
                let on = fill >= 1 ? 1 : IntroEase.clamp((fill - fromHub * 0.8) * 5)
                var a = 0.14 + 0.5 * on
                if live && !clock.still {
                    // A run moving toward the Mac (leftward): brightest where the run is.
                    let head = (clock.t * 1.1).truncatingRemainder(dividingBy: 1)
                    let pos = 1 - Double(i) / Double(n - 1)
                    let d = abs(pos - head)
                    a += 0.45 * max(0, 1 - d * 4) * on
                }
                let r: CGFloat = 2.4
                let color: Color = on > 0 ? ArtInk.color(at: Double(i) / Double(n - 1)) : theme.colors.label.color
                context.fill(Path(ellipseIn: CGRect(x: x - r, y: size.height / 2 - r, width: 2 * r, height: 2 * r)),
                             with: .color(color.opacity(min(a, 1))))
            }
        }
        .frame(width: 46, height: 12)
    }
}

// MARK: - C · Beacon

/// The cmux icon, calling: soft rings leave it while it waits for the Mac. Ready: the rings
/// stop, the icon answers with a beat, and a chip with the Mac's name docks under it.
private struct BeaconArt: View {
    let clock: ArtClock
    let macName: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let dock = clock.r.map { $0.isInfinite ? 1 : IntroEase.spring($0 - 0.35, duration: 0.6, bounce: 0.22) } ?? 0
        let beat = clock.r.map { $0.isInfinite ? 0 : sin(.pi * IntroEase.seg($0, 0.05, 0.6)) } ?? 0
        let ringsFade = 1 - clock.ready(0, 0.5)
        VStack(spacing: 18) {
            ZStack {
                Canvas { context, size in
                    let c = CGPoint(x: size.width / 2, y: size.height / 2)
                    let period = 2.7
                    for k in 0..<3 {
                        // Each ring leaves the icon and fades as it widens; still: three rings, evenly spaced.
                        let f = clock.still ? (Double(k) + 0.5) / 3
                            : ((clock.t + Double(k) * period / 3) / period).truncatingRemainder(dividingBy: 1)
                        let radius = 42 + CGFloat(f) * 56
                        let a = (1 - f) * (1 - f) * (dark ? 0.55 : 0.45) * ringsFade
                        guard a > 0.005 else { continue }
                        let rect = CGRect(x: c.x - radius, y: c.y - radius, width: 2 * radius, height: 2 * radius)
                        context.drawLayer { layer in
                            layer.opacity = a
                            layer.stroke(Path(ellipseIn: rect), with: ArtInk.linear(CGPoint(x: rect.minX, y: rect.minY),
                                                                                    CGPoint(x: rect.maxX, y: rect.maxY)),
                                         style: StrokeStyle(lineWidth: 1.4))
                        }
                    }
                }
                // Wider than the row, so the rings fade out rather than meet an edge.
                .frame(width: 240, height: 240)
                .allowsHitTesting(false)
                RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(LinearGradient(gradient: ArtInk.gradient, startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 72, height: 72)
                    .overlay(CmuxMark().fill(.white).frame(width: 25, height: 33).offset(x: 2))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(.white.opacity(0.18), lineWidth: 1))
                    .shadow(color: ArtInk.blue.opacity((dark ? 0.5 : 0.32) * (1 + beat)), radius: 16 + 10 * beat, y: 6)
                    .scaleEffect(1 + 0.07 * beat)
            }
            .frame(height: 112)
            chip(dock: dock)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Waiting: a placeholder chip, its text a soft bar. Ready: the Mac's name with a green dot.
    private func chip(dock: Double) -> some View {
        let ink = theme.colors.label.color
        return HStack(spacing: 7) {
            Image(systemName: "laptopcomputer").font(.system(size: 13, weight: .medium))
            ZStack(alignment: .leading) {
                Capsule().fill(ink.opacity(0.10)).frame(width: 92, height: 7).opacity(1 - dock)
                Text(verbatim: macName ?? "Your Mac")
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .opacity(dock)
            }
            Circle().fill(dock > 0.5 ? theme.colors.success.color : ink.opacity(0.18)).frame(width: 7, height: 7)
        }
        .foregroundStyle(ink.opacity(0.55 + 0.45 * dock))
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(Capsule().fill(theme.colors.surface.color))
        .overlay(Capsule().strokeBorder(ink.opacity(colorScheme == .dark ? 0.14 : 0.08), lineWidth: 1))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.07), radius: 8, y: 3)
        .frame(maxWidth: 240)
        .offset(y: CGFloat(1 - min(dock, 1)) * -6)
    }
}

// MARK: - D · Cells

/// A field of terminal cells. Waiting: a soft wave crosses it and a cursor blinks in the icon's
/// blue. Ready: the prompt's cells light in the
/// icon's gradient, one after another along the stroke, and the wave settles.
private struct CellsArt: View {
    let clock: ArtClock
    @Environment(\.colorScheme) private var colorScheme

    private static let cols = 25
    private static let rows = 13
    private static let cell: CGFloat = 8
    private static let pitch: CGFloat = 11

    /// The prompt's cells, in drawing order: the chevron from its top end round to its bottom end, then the cursor.
    private static let prompt: [(col: Int, row: Int)] = {
        var cells: [(col: Int, row: Int)] = []
        let left = 6, top = 1
        for r in 0...10 {
            let d = 5 - abs(r - 5)
            cells.append((col: left + d, row: top + r))
            cells.append((col: left + d + 1, row: top + r))
        }
        return cells
    }()
    private static let cursor: [(col: Int, row: Int)] = (14...18).map { (col: $0, row: 11) }

    var body: some View {
        Canvas { context, size in
            let gridW = CGFloat(Self.cols - 1) * Self.pitch + Self.cell
            let gridH = CGFloat(Self.rows - 1) * Self.pitch + Self.cell
            let ox = (size.width - gridW) / 2, oy = (size.height - gridH) / 2
            draw(&context, origin: CGPoint(x: ox, y: oy))
        }
    }

    private func draw(_ context: inout GraphicsContext, origin o: CGPoint) {
        typealias E = IntroEase
        let dark = colorScheme == .dark
        let ink = theme.colors.label.color
        let base = dark ? 0.09 : 0.055
        let wave = 1 - clock.ready(0, 0.6)
        func rect(_ c: Int, _ r: Int, grow: CGFloat = 1) -> CGRect {
            let s = Self.cell * grow
            let x = o.x + CGFloat(c) * Self.pitch + (Self.cell - s) / 2
            let y = o.y + CGFloat(r) * Self.pitch + (Self.cell - s) / 2
            return CGRect(x: x, y: y, width: s, height: s)
        }
        let promptSet = Set((Self.prompt + Self.cursor).map { $0.col * 100 + $0.row })

        // A cell of the field: the wave crossing it while waiting, fading toward the edges so the
        // field has no hard border.
        func field(_ c: Int, _ r: Int) -> Double {
            var a = base
            if !clock.still, wave > 0 {
                let phase = Double(c) * 0.32 + Double(r) * 0.16 - clock.t * 2.4
                let crest = pow(max(0, sin(phase)), 8)
                a += crest * (dark ? 0.16 : 0.10) * wave
            }
            let ex = abs(Double(c) - Double(Self.cols - 1) / 2) / (Double(Self.cols - 1) / 2)
            let ey = abs(Double(r) - Double(Self.rows - 1) / 2) / (Double(Self.rows - 1) / 2)
            return a * (1 - 0.75 * pow(max(ex, ey), 2.2))
        }
        for c in 0..<Self.cols {
            for r in 0..<Self.rows where !promptSet.contains(c * 100 + r) {
                context.fill(Path(roundedRect: rect(c, r), cornerRadius: 2), with: .color(ink.opacity(field(c, r))))
            }
        }

        // The prompt: hidden in the field while waiting, lighting cell by cell when the Mac allows the phone.
        let n = Self.prompt.count
        for (i, p) in Self.prompt.enumerated() {
            let f = Double(p.col - 6) / 6 // across the chevron, for the gradient
            let start = 0.1 + Double(i) / Double(n) * 0.8
            let on = clock.ready(start, start + 0.25)
            let pop = clock.r.map { $0.isInfinite ? 1 : E.spring($0 - start, duration: 0.45, bounce: 0.35) } ?? 0
            if on < 1 { context.fill(Path(roundedRect: rect(p.col, p.row), cornerRadius: 2), with: .color(ink.opacity(field(p.col, p.row) * (1 - on)))) }
            if on > 0 {
                context.drawLayer { layer in
                    layer.opacity = on
                    if dark { layer.addFilter(.shadow(color: ArtInk.blue.opacity(0.55), radius: 5)) }
                    layer.fill(Path(roundedRect: rect(p.col, p.row, grow: CGFloat(pop)), cornerRadius: 2),
                               with: .color(ArtInk.color(at: f)))
                }
            }
        }
        // The cursor: blinking while waiting, steady and lit once ready.
        let blinkOn = clock.still || clock.isReady || Int(clock.t * 1.7) % 2 == 0
        let cursorLit = clock.ready(1.0, 1.3)
        for (i, p) in Self.cursor.enumerated() {
            let f = 0.5 + Double(i) / Double(Self.cursor.count) * 0.5
            let a = blinkOn ? (clock.isReady ? 0.45 + 0.55 * cursorLit : 0.7) : field(p.col, p.row)
            context.fill(Path(roundedRect: rect(p.col, p.row), cornerRadius: 2),
                         with: .color(blinkOn ? ArtInk.color(at: f).opacity(a) : ink.opacity(a)))
        }
    }
}
#endif
