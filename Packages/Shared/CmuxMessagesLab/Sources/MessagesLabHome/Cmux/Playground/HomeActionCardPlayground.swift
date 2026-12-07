#if DEBUG
public import AppKit

/// DEBUG ONLY: Debug > Action Card Gallery. The dev build card in both looks (Card, the default Home draws,
/// and Button) and every state, light and dark, drawn by the transcript's own renderer
/// (``HomeActionCardRowProvider/draw(_:in:origin:width:dark:)``) over a painted ground so the glass shows.
/// The slider moves the download percent live; "Show" picks the looks; the caption shows the measured draw
/// cost per card. The labels are DEV-only English.
@MainActor
public final class HomeActionCardPlayground: NSObject {
    static let identifier = NSUserInterfaceItemIdentifier("cmux.home.actionCardPlayground")

    private let window: NSWindow
    private let grid = HomeActionCardGalleryView()
    private let percent = NSSlider(value: 37, minValue: 0, maxValue: 100, target: nil, action: nil)
    private let styles = NSSegmentedControl(labels: ["Both looks", "Card (default)", "Button"], trackingMode: .selectOne, target: nil, action: nil)
    private let look = NSSegmentedControl(labels: ["Light", "Dark", "Both"], trackingMode: .selectOne, target: nil, action: nil)
    private let caption = NSTextField(labelWithString: "")

    /// Shows the gallery (one window: a second call brings it front). `variant` 1 shows only Card, 2 only
    /// Button; `dark` shows one look; nil keeps what it shows (a new window: both looks, light and dark).
    public static func show(variant: Int? = nil, dark: Bool? = nil) {
        let open = NSApp.windows.first { $0.identifier == identifier }
        let playground = (open?.contentView as? HomeActionCardPlaygroundView)?.owner ?? HomeActionCardPlayground()
        if let variant { playground.styles.selectedSegment = min(2, max(0, variant)); playground.stylesChanged() }
        if let dark { playground.look.selectedSegment = dark ? 1 : 0; playground.lookChanged() }
        playground.window.makeKeyAndOrderFront(nil)
    }

    private override init() {
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1040, height: 760),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        super.init()
        window.identifier = Self.identifier
        window.title = "Action Card Gallery"
        window.isReleasedWhenClosed = false
        percent.target = self
        percent.action = #selector(percentChanged)
        styles.target = self
        styles.action = #selector(stylesChanged)
        styles.selectedSegment = 0
        look.target = self
        look.action = #selector(lookChanged)
        look.selectedSegment = 2
        caption.textColor = .secondaryLabelColor
        let label = NSTextField(labelWithString: "Download")
        percent.widthAnchor.constraint(equalToConstant: 220).isActive = true
        let bar = NSStackView(views: [label, percent, styles, look])
        bar.spacing = 12
        let stack = NSStackView(views: [bar, caption, grid])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 16, bottom: 16, right: 16)
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = HomeActionCardPlaygroundView()
        content.owner = self
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            stack.topAnchor.constraint(equalTo: content.topAnchor),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            grid.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -32),
        ])
        window.contentView = content
        window.center()
        percentChanged()
    }

    @objc private func percentChanged() {
        grid.percent = CrashGuard.int(percent.doubleValue.rounded(), in: 0...100)
        caption.stringValue = "Each card is drawn by the transcript renderer. Draw cost per card: " + grid.measure()
    }

    @objc func stylesChanged() {
        grid.styles = switch styles.selectedSegment { case 1: [.card]; case 2: [.button]; default: HomeActionCardStyle.allCases }
    }

    @objc func lookChanged() {
        grid.looks = switch look.selectedSegment { case 0: [false]; case 1: [true]; default: [false, true] }
    }
}

/// The gallery window's content; it keeps the playground alive while the window is open.
final class HomeActionCardPlaygroundView: NSView {
    var owner: HomeActionCardPlayground?
}

/// The gallery's grid: a column per look (light, dark) and style, a row per state.
final class HomeActionCardGalleryView: NSView {
    var percent = 37 { didSet { needsDisplay = true } }
    var looks: [Bool] = [false, true] { didSet { needsDisplay = true } }
    var styles: [HomeActionCardStyle] = HomeActionCardStyle.allCases { didSet { needsDisplay = true } }
    /// The transcript's renderer (its own instance: its own glass caches).
    let renderer = HomeActionCardRowProvider()
    override var isFlipped: Bool { true }

    static let link = "http://127.0.0.1:17320/pr-74371-0ff6350e"

    var states: [(String, HomeActionCardState)] {
        [
            ("Not downloaded", .init(phase: .absent)),
            ("Downloading", .init(phase: .downloading, percent: percent, receivedBytes: Int64(clamping: percent) * 3_660_000, totalBytes: 366_000_000)),
            ("Preparing", .init(phase: .preparing, percent: 100)),
            ("Opened", .init(phase: .ready)),
            ("Failed", .init(phase: .failed, detail: "Not in the build cache")),
        ]
    }

    func card(_ state: HomeActionCardState, _ style: HomeActionCardStyle) -> HomeActionCard {
        var card = HomeActionCards.card(label: "\u{25B6} Open dev build", url: Self.link)
            ?? HomeActionCard(kind: .devBuild, id: "pr-74371-0ff6350e", url: Self.link, label: "Open dev build")
        card.state = state
        card.style = style
        return card
    }

    /// p50 and p95 of 400 draws of every state and style into a 2x bitmap, in milliseconds.
    func measure() -> String {
        guard let ctx = CGContext(data: nil, width: 760, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue) else { return "n/a" }
        ctx.scaleBy(x: 2, y: -2)
        ctx.translateBy(x: 0, y: -100)
        var samples: [Double] = []
        let all = states.map(\.1)
        for i in 0..<400 {
            let item = card(all[checked: i % all.count] ?? .init(), i % 2 == 0 ? .card : .button)
            let t0 = DispatchTime.now().uptimeNanoseconds
            renderer.draw(item, in: ctx, origin: .zero, width: 360, dark: i % 4 < 2)
            samples.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)
        }
        samples.sort()
        return String(format: "p50 %.3f ms, p95 %.3f ms (400 draws)", samples[checked: samples.count / 2] ?? 0,
                      samples[checked: samples.count * 95 / 100] ?? 0)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let columns = looks.flatMap { dark in styles.map { (dark, $0) } }
        let gap: CGFloat = 14
        let colWidth = (bounds.width - gap * CGFloat(columns.count - 1)) / CGFloat(columns.count)
        let header: CGFloat = 26, rowHeight: CGFloat = 112
        for (c, column) in columns.enumerated() {
            let x = CGFloat(c) * (colWidth + gap)
            let panel = CGRect(x: x, y: 0, width: colWidth, height: header + rowHeight * CGFloat(states.count) + 10)
            ground(ctx, panel, dark: column.0)
            let title = "\(column.0 ? "Dark" : "Light") · \(column.1 == .card ? "Card (default)" : "Button")"
            TextDraw.line(title, font: .systemFont(ofSize: 12, weight: .semibold), color: column.0 ? .white : .black,
                          x: x + 12, baseline: 18, in: ctx)
            for (r, (name, state)) in states.enumerated() {
                let y = header + CGFloat(r) * rowHeight
                TextDraw.line(name, font: .systemFont(ofSize: 11), color: (column.0 ? NSColor.white : .black).withAlphaComponent(0.6),
                              x: x + 12, baseline: y + 18, in: ctx)
                renderer.draw(card(state, column.1), in: ctx, origin: CGPoint(x: x + 12, y: y + 26),
                                               width: min(360, colWidth - 24), dark: column.0)
            }
        }
    }

    /// A painted ground (warm top, cool bottom) so the glass has something to show through.
    private func ground(_ ctx: CGContext, _ r: CGRect, dark: Bool) {
        let colors = dark
            ? [NSColor(srgbRed: 0.20, green: 0.16, blue: 0.22, alpha: 1).cgColor, NSColor(srgbRed: 0.08, green: 0.12, blue: 0.16, alpha: 1).cgColor]
            : [NSColor(srgbRed: 0.98, green: 0.90, blue: 0.82, alpha: 1).cgColor, NSColor(srgbRed: 0.80, green: 0.88, blue: 0.93, alpha: 1).cgColor]
        guard let g = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 1]) else { return }
        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: r, cornerWidth: 12, cornerHeight: 12, transform: nil))
        ctx.clip()
        ctx.drawLinearGradient(g, start: CGPoint(x: r.minX, y: r.minY), end: CGPoint(x: r.maxX, y: r.maxY), options: [])
        ctx.restoreGState()
    }
}
#endif
