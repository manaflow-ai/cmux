public import AppKit
import CmuxNextDesignTokens
import CmuxNextWakeups

/// The menu style gallery (Cmd-Shift-P "Menu Style Gallery", Debug `menus.gallery`): one sample
/// menu in every ``MenuStyle`` side by side, real ``GlassMenu`` rows on real cards, each card pinned to its
/// style, over a busy backdrop so the glass shows what it does over a page. The sample menus mirror the
/// menus in Lawrence's screenshots of 2026-12-03 (the sidebar group menu, the browser's More menu, the
/// account menu, page info, extensions, the Chief card). Every card shows its second row highlighted.
@MainActor
public final class MenuStyleGallery {
    public typealias Sample = MenuStyleGallerySample

    private var window: NSWindow?
    private let grid = NSView()
    private var menus: [GlassMenu] = []
    private(set) public var sample: Sample = .groupMenu
    /// The sample rows' target: their actions do nothing.
    private let target = MenuStyleGalleryTarget()
    private let picker = NSSegmentedControl()
    private let appearancePicker = NSSegmentedControl()
    private let comparePicker = NSSegmentedControl()
    private var compare: MenuStyleGalleryCompare = .styles
    /// The live menu a demo opened (``play(_:)``), and the demo's steps.
    private var live: GlassMenu?
    private lazy var demoTimer = DemandTimer(owner: "menuStyleGallery.demo")
    /// The gallery's own theme: the app's under System, a plain light or dark theme under Light and Dark, so
    /// the cards' ink, veil and highlight are the ones that theme gives (the window's appearance alone leaves
    /// the app theme's ink on every card).
    private let scope = ThemeScope(level: .room)
    private var appearance: MenuStyleGalleryAppearance = .system

    public init() {}

    /// The gallery window's number (`debug.window_snapshot {"window": …}`), nil while closed.
    public var windowNumber: Int? { window?.isVisible == true ? window?.windowNumber : nil }

    /// Shows the gallery on `sample`, in `appearance`.
    @discardableResult
    public func show(sample: Sample? = nil, appearance: MenuStyleGalleryAppearance = .system,
                     compare: MenuStyleGalleryCompare = .styles) -> NSWindow {
        let window = self.window ?? makeWindow()
        self.window = window
        apply(appearance)
        if let sample, sample != .off { self.sample = sample }
        self.compare = compare
        picker.selectedSegment = Sample.samples.firstIndex(of: self.sample) ?? 0
        comparePicker.selectedSegment = MenuStyleGalleryCompare.allCases.firstIndex(of: compare) ?? 0
        rebuild()
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// Closes the gallery window.
    public func close() {
        demoTimer.cancel()
        live?.close()
        window?.close()
    }

    /// Plays `demo` with the real sample menu, opened live under the gallery's bar (recordings of the submenu
    /// motion and the text box's search): the submenu row rests under the pointer, or "mov" is typed a letter
    /// at a time; the menu closes after.
    public func play(_ demo: MenuStyleGalleryDemo) {
        guard let window, demo != .off else { return }
        demoTimer.cancel()
        live?.close()
        let sample = demo == .search && !self.sample.hasHeader ? .workspaceMenu : self.sample
        let glass = GlassMenu(menu: Self.menu(for: sample, target: target))
        live = glass
        let content = window.contentLayoutRect
        let anchor = window.convertToScreen(NSRect(x: content.minX + 40, y: content.maxY - 70, width: 1, height: 1))
        guard glass.show(at: anchor, in: window, preferred: .below) else { return }
        var steps: [@MainActor @Sendable () -> Void] = []
        switch demo {
        case .submenu:
            if let row = (0..<glass.list.rowCount).first(where: { glass.list.row(at: $0)?.item?.submenu != nil }) {
                steps.append { [weak glass] in glass?.hoverRow(row) }
                steps.append {}
                steps.append {}
                steps.append {}
            }
        case .search:
            for count in 1...3 { steps.append { [weak glass] in glass?.header?.showQuery(String("mov".prefix(count))) } }
            steps.append {}
            steps.append {}
        case .off:
            break
        }
        steps.append { [weak glass] in glass?.close() }
        runDemo(steps)
    }

    /// Runs `steps` 400 ms apart.
    private func runDemo(_ steps: [@MainActor @Sendable () -> Void]) {
        guard let step = steps.first else { return }
        let rest = Array(steps.dropFirst())
        demoTimer.schedule(after: .milliseconds(400)) { @MainActor [weak self] in
            step()
            self?.runDemo(rest)
        }
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1400, height: 900),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Menu Style Gallery"
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        window.identifier = NSUserInterfaceItemIdentifier("cmux.menu-style-gallery")
        let root = MenuStyleGalleryBackdrop()
        window.contentView = root

        picker.segmentCount = Sample.samples.count
        for (index, sample) in Sample.samples.enumerated() {
            picker.setLabel(sample.title, forSegment: index)
        }
        picker.trackingMode = .selectOne
        picker.target = self
        picker.action = #selector(pickSample)
        appearancePicker.segmentCount = 3
        ["System", "Dark", "Light"].enumerated().forEach { appearancePicker.setLabel($1, forSegment: $0) }
        appearancePicker.trackingMode = .selectOne
        appearancePicker.selectedSegment = 0
        appearancePicker.target = self
        appearancePicker.action = #selector(pickAppearance)
        comparePicker.segmentCount = MenuStyleGalleryCompare.allCases.count
        MenuStyleGalleryCompare.allCases.enumerated().forEach { comparePicker.setLabel($1.tunableTitle, forSegment: $0) }
        comparePicker.trackingMode = .selectOne
        comparePicker.selectedSegment = 0
        comparePicker.target = self
        comparePicker.action = #selector(pickCompare)
        let bar = NSStackView(views: [picker, comparePicker, appearancePicker])
        bar.orientation = .horizontal
        bar.spacing = 16
        bar.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(bar)
        root.addSubview(grid)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            bar.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            grid.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 10),
            grid.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            grid.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        scope.adopt(window)
        return window
    }

    @objc private func pickSample() {
        sample = Sample.samples[max(0, picker.selectedSegment)]
        rebuild()
    }

    @objc private func pickCompare() {
        compare = MenuStyleGalleryCompare.allCases[max(0, comparePicker.selectedSegment)]
        rebuild()
    }

    @objc private func pickAppearance() {
        let all = MenuStyleGalleryAppearance.allCases
        apply(all[min(max(0, appearancePicker.selectedSegment), all.count - 1)])
        rebuild()
    }

    /// Puts the gallery in `appearance`'s theme (``Self/theme(_:)``) and its appearance.
    private func apply(_ appearance: MenuStyleGalleryAppearance) {
        self.appearance = appearance
        appearancePicker.selectedSegment = MenuStyleGalleryAppearance.allCases.firstIndex(of: appearance) ?? 0
        let theme = Self.theme(appearance)
        scope.setOverride(theme?.spec, input: theme?.input, animated: false)
        if let window { scope.adopt(window) }
    }

    /// A plain light or dark theme (macOS's own window grays and label ink); nil under System (the app's).
    static func theme(_ appearance: MenuStyleGalleryAppearance) -> (spec: ThemeSpec?, input: ThemeInput)? {
        func rgb(_ hex: Int) -> ThemeRGB {
            ThemeRGB(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
        }
        switch appearance {
        case .system: return nil
        case .light: return (ThemeSpec("Menu Gallery Light"), ThemeInput(background: rgb(0xF5F5F7), foreground: rgb(0x1D1D1F)))
        case .dark: return (ThemeSpec("Menu Gallery Dark"), ThemeInput(background: rgb(0x1E1E1E), foreground: rgb(0xE5E5EA)))
        }
    }

    /// Lays out one card per style: five across, captions under each.
    private func rebuild() {
        grid.subviews.forEach { $0.removeFromSuperview() } // visible-only: nine cards and captions, every one on screen
        menus = []
        var cards: [(title: String, why: String, style: MenuStyle, card: NSView, size: CGSize)] = []
        if compare == .styles {
            for style in MenuStyle.allCases {
                let menu = Self.menu(for: sample, target: target)
                let glass = MenuStyle.rendering(style) { GlassMenu(menu: menu) }
                guard let (card, size) = MenuStyle.rendering(style, { glass.galleryCard(highlighting: 1) }) else { continue }
                menus.append(glass)
                cards.append((style.title, style.rationale, style, card, size))
            }
        } else {
            // Every text box in the style in use, on a sample that has one.
            let style = DesignSettings.shared.menuStyle, sample = sample.hasHeader ? sample : .workspaceMenu
            let surfaces = DesignSettings.shared.menuSurfaces
            for field in MenuHeaderField.allCases {
                let previous = surfaces.headerFieldOverride
                surfaces.headerFieldOverride = field
                defer { surfaces.headerFieldOverride = previous }
                let menu = Self.menu(for: sample, target: target)
                let glass = MenuStyle.rendering(style) { GlassMenu(menu: menu) }
                let query = compare == .textBoxSearch ? "mo" : nil
                guard let (card, size) = MenuStyle.rendering(style, { glass.galleryCard(highlighting: 1, query: query) }) else { continue }
                menus.append(glass)
                cards.append((field.title, field.rationale, style, card, size))
            }
        }
        let columns = 5
        let cellWidth = (cards.map(\.size.width).max() ?? 240) + 28
        let cellHeight = (cards.map(\.size.height).max() ?? 300) + 64
        let total = CGFloat(columns) * cellWidth
        let rows = (cards.count + columns - 1) / columns
        let gridHeight = CGFloat(rows) * cellHeight + 8
        let barHeight: CGFloat = 50
        let width = max(total + 24, 900)
        if let window {
            window.setContentSize(CGSize(width: width, height: gridHeight + barHeight))
            window.contentView?.layoutSubtreeIfNeeded()
        }
        let gridTop = grid.bounds.height > 0 ? grid.bounds.height : gridHeight
        let left = (width - total) / 2
        for (index, (title, why, style, card, size)) in cards.enumerated() {
            let column = index % columns, row = index / columns
            let x = left + CGFloat(column) * cellWidth + 14
            // y-up: rows go down from the top of the grid.
            let top = gridTop - CGFloat(row) * cellHeight - 8
            let shadow = MenuStyleGalleryShadow(frame: NSRect(x: x, y: top - 40 - size.height, width: size.width, height: size.height))
            shadow.style = style
            shadow.autoresizingMask = [.minYMargin]
            card.frame = shadow.bounds
            shadow.addSubview(card)
            let caption = NSTextField(wrappingLabelWithString: "\(title): \(why)")
            caption.font = Typography.caption
            // A plate under the caption so it reads over the busy backdrop.
            caption.drawsBackground = true
            caption.backgroundColor = grid.performWithTheme { Palette.windowBackground.withAlphaComponent(0.85) }
            caption.textColor = grid.performWithTheme { Palette.textPrimary }
            caption.maximumNumberOfLines = 2
            caption.frame = NSRect(x: x, y: top - 34, width: cellWidth - 20, height: 32)
            caption.autoresizingMask = [.minYMargin]
            grid.addSubview(shadow)
            grid.addSubview(caption)
        }
        // The cards were made outside the window, against the app's theme: run every view's theme hook
        // again, now in the gallery's scope.
        if let window { scope.adopt(window) }
    }
}

extension GlassMenu {
    /// The menu's card on its own, loaded at its fitting size and out of its panel, with row `index`
    /// highlighted: the gallery shows it in place of a popup.
    func galleryCard(highlighting index: Int, query: String? = nil) -> (NSView, CGSize)? {
        menu.update()
        let rows = GlassMenuRow.rows(of: menu)
        guard rows.contains(where: { $0.item != nil }) else { return nil }
        applyLook(MenuStyle.active.spec.look(over: DesignSettings.shared.menuLook))
        installHeader()
        header?.isStatic = true
        baseRows = rows
        list.load(rows)
        if let query { header?.showQuery(query) }
        let size = cardSize()
        surface.removeFromSuperview()
        surface.frame = NSRect(origin: .zero, size: size)
        surface.layoutSubtreeIfNeeded()
        layoutCard()
        if query == nil {
            let first = (0..<list.rowCount).filter { list.row(at: $0)?.item?.isEnabled == true }
            if first.indices.contains(index) { list.highlight(first[index]) }
        }
        return (surface, size)
    }
}

/// The actions of the gallery's sample rows: they do nothing.
@MainActor
final class MenuStyleGalleryTarget: NSObject {    @objc func noop(_ sender: NSMenuItem) {}
}

/// A card's drop shadow in the gallery, in its style's strength (a popup's comes from its panel).
@MainActor
final class MenuStyleGalleryShadow: NSView {
    var style: MenuStyle = .current {
        didSet { needsDisplay = true }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let spec = style.spec
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOffset = CGSize(width: 0, height: -6)
        switch spec.shadow {
        case .strong:
            layer?.shadowOpacity = 0.35
            layer?.shadowRadius = 18
        case .subtle:
            layer?.shadowOpacity = 0.14
            layer?.shadowRadius = 10
        default:
            layer?.shadowOpacity = 0.24
            layer?.shadowRadius = 14
        }
        let radius = spec.cornerRadius ?? GlassMenuMaterial.menuCornerRadius
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}

/// Busy content behind the gallery's cards: colored bands and lines of text, as a page or a terminal
/// would put behind a menu.
@MainActor
final class MenuStyleGalleryBackdrop: NSView {
    override var isFlipped: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        performWithTheme { Palette.surfaceBackground }.setFill()
        bounds.fill()
        let colors: [NSColor] = [.systemRed, .systemOrange, .systemYellow, .systemGreen, .systemTeal, .systemBlue, .systemPurple, .systemPink]
        let band: CGFloat = 46
        var x = -bounds.height
        var index = 0
        while x < bounds.width {
            let path = NSBezierPath()
            path.move(to: CGPoint(x: x, y: 0))
            path.line(to: CGPoint(x: x + band, y: 0))
            path.line(to: CGPoint(x: x + band + bounds.height, y: bounds.height))
            path.line(to: CGPoint(x: x + bounds.height, y: bounds.height))
            path.close()
            colors[index % colors.count].withAlphaComponent(dark ? 0.55 : 0.45).setFill()
            path.fill()
            x += band * 2
            index += 1
        }
        let text = "func handle(event: NSEvent) -> Bool { guard let window else { return false } // 12:04:31 build ok  "
        let attributes: [NSAttributedString.Key: Any] = [
            .font: Typography.system(.monospaced, size: Typography.body.pointSize),
            .foregroundColor: performWithTheme { Palette.textPrimary }.withAlphaComponent(0.8),
        ]
        var y: CGFloat = 4
        while y < bounds.height {
            (String(repeating: text, count: 4) as NSString).draw(at: CGPoint(x: 6 - (y.truncatingRemainder(dividingBy: 90)), y: y), withAttributes: attributes)
            y += 18
        }
    }
}
