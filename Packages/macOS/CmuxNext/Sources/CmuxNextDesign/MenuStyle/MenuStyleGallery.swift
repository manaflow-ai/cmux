public import AppKit

/// The menu style gallery (Cmd-Shift-P "Menu Style Gallery", `debug.menu_style {"gallery": …}`): one sample
/// menu in every ``MenuStyle`` side by side, real ``GlassMenu`` rows on real cards, each card pinned to its
/// style, over a busy backdrop so the glass shows what it does over a page. The sample menus mirror the
/// menus in Lawrence's screenshots of 2026-12-03 (the sidebar group menu, the browser's More menu, the
/// account menu, page info, extensions, the Chief card). Every card shows its second row highlighted.
@MainActor
public final class MenuStyleGallery {
    public static let shared = MenuStyleGallery()

    /// A sample menu.
    public enum Sample: String, CaseIterable, Sendable {
        case groupMenu, browserMenu, accountMenu, pageInfo, extensions, chief

        public var title: String {
            switch self {
            case .groupMenu: "Sidebar group"
            case .browserMenu: "Browser More"
            case .accountMenu: "Account"
            case .pageInfo: "Site info"
            case .extensions: "Extensions"
            case .chief: "Chief"
            }
        }
    }

    private var window: NSWindow?
    private let grid = NSView()
    private var menus: [GlassMenu] = []
    private(set) public var sample: Sample = .groupMenu
    private let picker = NSSegmentedControl()
    private let appearancePicker = NSSegmentedControl()

    public init() {}

    /// The gallery window's number (`debug.window_snapshot {"window": …}`), nil while closed.
    public var windowNumber: Int? { window?.isVisible == true ? window?.windowNumber : nil }

    /// Shows the gallery on `sample`, in `appearance` (nil: the app's).
    @discardableResult
    public func show(sample: Sample? = nil, appearance: NSAppearance.Name? = nil) -> NSWindow {
        let window = self.window ?? makeWindow()
        self.window = window
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        appearancePicker.selectedSegment = window.appearance?.name == .aqua ? 2 : window.appearance?.name == .darkAqua ? 1 : 0
        if let sample { self.sample = sample }
        picker.selectedSegment = Sample.allCases.firstIndex(of: self.sample) ?? 0
        rebuild()
        if !window.isVisible { window.center() }
        window.makeKeyAndOrderFront(nil)
        return window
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

        picker.segmentCount = Sample.allCases.count
        for (index, sample) in Sample.allCases.enumerated() {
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
        let bar = NSStackView(views: [picker, appearancePicker])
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
        ThemeScope.app.adopt(window)
        return window
    }

    @objc private func pickSample() {
        sample = Sample.allCases[max(0, picker.selectedSegment)]
        rebuild()
    }

    @objc private func pickAppearance() {
        window?.appearance = switch appearancePicker.selectedSegment {
        case 1: NSAppearance(named: .darkAqua)
        case 2: NSAppearance(named: .aqua)
        default: nil
        }
        rebuild()
    }

    /// Lays out one card per style: five across, captions under each.
    private func rebuild() {
        grid.subviews.forEach { $0.removeFromSuperview() }
        menus = []
        let styles = MenuStyle.allCases
        var cards: [(MenuStyle, NSView, CGSize)] = []
        for style in styles {
            let menu = Self.menu(for: sample)
            let glass = MenuStyle.rendering(style) { GlassMenu(menu: menu) }
            guard let (card, size) = MenuStyle.rendering(style, { glass.galleryCard(highlighting: 1) }) else { continue }
            menus.append(glass)
            cards.append((style, card, size))
        }
        let columns = 5
        let cellWidth = (cards.map(\.2.width).max() ?? 240) + 28
        let cellHeight = (cards.map(\.2.height).max() ?? 300) + 64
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
        for (index, (style, card, size)) in cards.enumerated() {
            let column = index % columns, row = index / columns
            let x = left + CGFloat(column) * cellWidth + 14
            // y-up: rows go down from the top of the grid.
            let top = gridTop - CGFloat(row) * cellHeight - 8
            let shadow = MenuStyleGalleryShadow(frame: NSRect(x: x, y: top - 40 - size.height, width: size.width, height: size.height))
            shadow.style = style
            shadow.autoresizingMask = [.minYMargin]
            card.frame = shadow.bounds
            shadow.addSubview(card)
            let caption = NSTextField(wrappingLabelWithString: "\(style.title): \(style.rationale)")
            caption.font = .systemFont(ofSize: 11, weight: .medium)
            caption.textColor = .labelColor
            caption.maximumNumberOfLines = 2
            caption.frame = NSRect(x: x, y: top - 34, width: cellWidth - 20, height: 32)
            caption.autoresizingMask = [.minYMargin]
            grid.addSubview(shadow)
            grid.addSubview(caption)
        }
    }

    // MARK: Samples

    static func menu(for sample: Sample) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, _ symbol: String? = nil, key: String = "", modifiers: NSEvent.ModifierFlags = .command,
                 enabled: Bool = true, state: NSControl.StateValue = .off, submenu: [String]? = nil) {
            let item = NSMenuItem(title: title, action: enabled ? #selector(MenuStyleGalleryTarget.noop(_:)) : nil, keyEquivalent: key)
            item.keyEquivalentModifierMask = modifiers
            item.target = MenuStyleGalleryTarget.shared
            item.isEnabled = enabled
            item.state = state
            if let symbol { item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
            if let submenu {
                let sub = NSMenu()
                submenu.forEach { sub.addItem(withTitle: $0, action: #selector(MenuStyleGalleryTarget.noop(_:)), keyEquivalent: "").target = MenuStyleGalleryTarget.shared }
                item.submenu = sub
            }
            menu.addItem(item)
        }
        func separator() { menu.addItem(.separator()) }
        switch sample {
        case .groupMenu:
            add("New Workspace in Group", "plus")
            add("Move to New Window", "macwindow")
            add("Close All in Group", "xmark")
            separator()
            add("Pin Group", "pin")
            add("Move to Top", "arrow.up.to.line")
            add("Sort", "arrow.up.arrow.down", submenu: ["Manual", "Name", "Recent"])
            separator()
            add("Ungroup", "rectangle.3.group")
            add("Delete Group", "trash")
        case .browserMenu:
            add("Find in Page…", "magnifyingglass", key: "f")
            add("Print…", "printer", key: "p")
            separator()
            add("Emulate Device", "iphone")
            add("Take Screenshot", "camera.viewfinder")
            add("Import", "square.and.arrow.down")
            separator()
            add("Passwords", "key")
            add("Downloads", "arrow.down.circle", key: "j", modifiers: [.command, .shift])
            add("History", "clock", key: "y")
            add("Clear History…", "clock.arrow.circlepath")
            add("Tools", "wrench.and.screwdriver", submenu: ["Developer Tools", "View Source", "Task Manager"])
            separator()
            add("Settings…", "gearshape", key: ",")
        case .accountMenu:
            add("Lawrence Chen", "person.crop.circle", enabled: false)
            separator()
            add("Default", "person", state: .on)
            add("Work", "briefcase")
            add("Workspaces", "rectangle.stack", submenu: ["Move Linux CI off Freestyle", "Menu redesign"])
            separator()
            add("Rename Browser Profile…", "pencil")
            add("Accounts…", "person.2")
            separator()
            add("Sign Out", "rectangle.portrait.and.arrow.right")
        case .pageInfo:
            add("Connection is secure", "lock")
            add("Cookies and site data", "list.bullet.rectangle")
            add("Site settings", "slider.horizontal.3")
            separator()
            add("About this page", "info.circle")
        case .extensions:
            add("1Password", "key.fill")
            add("Bitwarden", "shield.lefthalf.filled")
            add("uBlock Origin", "hand.raised")
            separator()
            add("Manage Extensions", "puzzlepiece.extension")
            add("Get Extensions", "bag")
        case .chief:
            add("Details", "info.circle")
            add("Runs on this Mac", "desktopcomputer")
            add("Diagnostics", "stethoscope")
            separator()
            add("Edit Chief…", "pencil")
        }
        return menu
    }
}

extension GlassMenu {
    /// The menu's card on its own, loaded at its fitting size and out of its panel, with row `index`
    /// highlighted: the gallery shows it in place of a popup.
    func galleryCard(highlighting index: Int) -> (NSView, CGSize)? {
        menu.update()
        let rows = GlassMenuRow.rows(of: menu)
        guard rows.contains(where: { $0.item != nil }) else { return nil }
        applyLook(MenuStyle.active.spec.look(over: DesignSettings.shared.menuLook))
        list.load(rows)
        let size = list.fittingMenuSize()
        surface.removeFromSuperview()
        surface.frame = NSRect(origin: .zero, size: size)
        surface.layoutSubtreeIfNeeded()
        list.frame = surface.contentView.bounds
        list.autoresizingMask = [.width, .height]
        let first = (0..<list.rowCount).filter { list.row(at: $0)?.item?.isEnabled == true }
        if first.indices.contains(index) { list.highlight(first[index]) }
        return (surface, size)
    }
}

/// The actions of the gallery's sample rows: they do nothing.
@MainActor
final class MenuStyleGalleryTarget: NSObject {
    static let shared = MenuStyleGalleryTarget()
    @objc func noop(_ sender: NSMenuItem) {}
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
        (dark ? NSColor(white: 0.10, alpha: 1) : NSColor(white: 0.97, alpha: 1)).setFill()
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
            .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            .foregroundColor: dark ? NSColor(white: 0.85, alpha: 0.8) : NSColor(white: 0.15, alpha: 0.8),
        ]
        var y: CGFloat = 4
        while y < bounds.height {
            (String(repeating: text, count: 4) as NSString).draw(at: CGPoint(x: 6 - (y.truncatingRemainder(dividingBy: 90)), y: y), withAttributes: attributes)
            y += 18
        }
    }
}
