import AppKit
import CmuxNextDesign

/// The helper app as a row to drag into a Privacy & Security list, styled
/// like a row of that list: its small icon and name, a hover fill in the
/// row's shape, and a drag that carries the app's file URL (what System
/// Settings' lists accept). The panel lays its resting card under it.
final class HelperAppTile: NSView, NSDraggingSource {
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

    let appURL: URL
    /// The app icon's side in points.
    static let iconSide: CGFloat = 24
    /// The row's height, as a row of System Settings' app lists.
    static let height: CGFloat = 36
    /// The icon's inset from the row's leading edge.
    private static let inset: CGFloat = 8
    /// Room between the icon and the name.
    private static let spacing: CGFloat = 8
    /// Where the name starts, from the row's leading edge.
    static let nameInset: CGFloat = inset + iconSide + spacing
    /// The icon's center from the row's leading edge (20 pt, as in System Settings' lists).
    static let iconCenter: CGFloat = inset + iconSide / 2
    private(set) lazy var hover = ChromeHover(self, cornerRadius: HelperDragPanel.rowRadius)
    /// Called when a drag of the app ended in another app (System Settings' list).
    var onDrop: (() -> Void)?
    /// The app's icon and name: the panel lines its arrow up over the icon and its text with the name.
    let icon: NSImageView
    let name: ChromeLabel
    /// The icon and the name together: the drag lifts them out of the row, which stays empty
    /// until the drag ends.
    let content: NSStackView
    /// The drag this press started, from its start until it ends: one per press, and the row is
    /// empty only while it runs (cmux#65903: a drag that never started left the row a blank box).
    private(set) var dragging = false
    /// The press started a drag already: later drag events of the same press start no second one.
    private var pressDragged = false
    private var appliedLayoutBounds: NSRect?
    private var appliedTextColor: ColorKey?
    var layoutApplyCount = 0
    var themeApplyCount = 0

    init(appURL: URL, image: NSImage) {
        self.appURL = appURL
        icon = NSImageView(image: image)
        let title = Self.displayName(appURL)
        name = OnboardingLabel.make(title, font: Typography.system(size: TypeScale.body))
        content = NSStackView(views: [icon, name])
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyUpOrDown
        let stack = content
        stack.spacing = Self.spacing
        stack.alignment = .centerY
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Self.height),
            icon.widthAnchor.constraint(equalToConstant: Self.iconSide), icon.heightAnchor.constraint(equalToConstant: Self.iconSide),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.inset),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -Self.inset),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        applyTheme()
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    /// The name Finder shows (localized, no extension).
    static func displayName(_ appURL: URL) -> String {
        let name = FileManager.default.displayName(atPath: appURL.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }

    /// The panel sits over System Settings with cmux in the background:
    /// the first click must start the drag.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func applyTheme() {
        performWithTheme {
            let primary = Palette.textPrimary
            let key = ColorKey(primary)
            guard appliedTextColor != key else { return }
            appliedTextColor = key
            themeApplyCount += 1
            name.textColor = primary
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
        pressDragged = false
        // A drag that never reported its end (its session never started) gives the row back.
        if !dragging, content.alphaValue != 1 { content.alphaValue = 1 }
    }

    override func mouseDragged(with event: NSEvent) {
        if hover.state.pressed { hover.state.pressed = false }
        guard !pressDragged, !dragging else { return }
        pressDragged = true
        let item = NSDraggingItem(pasteboardWriter: appURL as NSURL)
        // The whole row's content (icon and name) follows the pointer, as a row picked out of a list.
        item.setDraggingFrame(content.frame, contents: snapshot(of: content) ?? icon.image)
        let session = beginDraggingSession(with: [item], event: event, source: self)
        // A cancelled drag slides back into the row, which then shows its content again.
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    /// The view as an image, at the screen's scale.
    private func snapshot(of view: NSView) -> NSImage? {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
        view.cacheDisplay(in: view.bounds, to: rep)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(rep)
        return image
    }

    override func mouseUp(with event: NSEvent) {
        if hover.state.pressed { hover.state.pressed = false }
        pressDragged = false
        if !dragging, content.alphaValue != 1 { content.alphaValue = 1 }
    }

    /// The drag started: its image carries the row's content, so the row shows empty under it.
    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        dragging = true
        content.alphaValue = 0
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    /// The drag ended (dropped, cancelled or refused): the row shows its content again and the next
    /// press starts a new drag.
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragging = false
        pressDragged = false
        content.alphaValue = 1
        if hover.state.pressed { hover.state.pressed = false }
        if !operation.isEmpty { onDrop?() }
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
