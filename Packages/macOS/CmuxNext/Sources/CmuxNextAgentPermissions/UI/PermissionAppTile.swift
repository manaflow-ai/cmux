import AppKit
import CmuxNextDesign

/// The app that gets the grant, as a tile to drag into a Privacy & Security
/// list: its icon and name, a hover fill, and a drag that carries the app's
/// file URL (what System Settings' lists accept).
final class PermissionAppTile: NSView, NSDraggingSource {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private let appURL: URL
    /// The row's icon and its drag image: Computer Use's tile for the helper, else the app's own icon.
    private let image: NSImage
    private let nameLabel: NSTextField
    private lazy var hover = ChromeHover(self)
    private var appliedLayoutBounds: NSRect?
    private var appliedTextColor: ColorKey?
    var layoutApplyCount = 0
    var themeApplyCount = 0

    /// - Parameters:
    ///   - appURL: the app that gets the grant.
    ///   - computerUseHelper: `appURL` is the Computer Use helper: the row draws Computer Use's tile
    ///     (``ComputerUseAppIcon``), not the helper bundle's icon (blank in a copy an older build staged).
    init(appURL: URL, computerUseHelper: Bool = false) {
        self.appURL = appURL
        image = computerUseHelper ? ComputerUseAppIcon.image(forApp: appURL) : NSWorkspace.shared.icon(forFile: appURL.path)
        let title = Self.displayName(appURL)
        nameLabel = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        let icon = NSImageView(image: image)
        icon.imageScaling = .scaleProportionallyUpOrDown
        nameLabel.font = .systemFont(ofSize: TypeScale.body, weight: TypeScale.emphasis)
        let stack = NSStackView(views: [icon, nameLabel])
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 32), icon.heightAnchor.constraint(equalToConstant: 32),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8), stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        applyTheme()
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") } // crash-allow: never decoded from a nib

    /// The name Finder shows (localized, no extension).
    static func displayName(_ appURL: URL) -> String {
        let name = FileManager.default.displayName(atPath: appURL.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    /// The card floats over System Settings with cmux in the background: the first click starts the drag.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func applyTheme() {
        performWithTheme {
            let primary = Palette.textPrimary
            let key = ColorKey(primary)
            guard appliedTextColor != key else { return }
            appliedTextColor = key
            themeApplyCount += 1
            nameLabel.textColor = primary
        }
    }

    override func layout() {
        super.layout()
        guard appliedLayoutBounds != bounds else { return }
        appliedLayoutBounds = bounds
        layoutApplyCount += 1
        hover.layout()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hover.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        if !hover.state.hovering { hover.state.hovering = true }
    }

    override func mouseExited(with event: NSEvent) {
        if hover.state.hovering { hover.state.hovering = false }
    }

    override func mouseDown(with event: NSEvent) {
        if !hover.state.pressed { hover.state.pressed = true }
    }

    override func mouseUp(with event: NSEvent) {
        if hover.state.pressed { hover.state.pressed = false }
    }

    override func mouseDragged(with event: NSEvent) {
        if hover.state.pressed { hover.state.pressed = false }
        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        item.setDraggingFrame(NSRect(x: 10, y: (bounds.height - 32) / 2, width: 32, height: 32),
                              contents: image)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
        hover.refresh(animated: false)
    }
}
