import AppKit
import CmuxNextDesign

/// The bubble's card: the theme's glass at Chrome's bubble radius, hosting the content edge to edge,
/// with Chrome's opaque surface over it under the standard look (``ExtensionsMenuStyle/chromeSurface``).
/// The host draws the popup shadow around it (``PopupHostView``).
final class ExtensionsMenuCardView: NSView {
    let glass: OverlaySurfaceView
    let content: ExtensionsMenuView

    init(content: ExtensionsMenuView, style: ExtensionsMenuStyle = .standard) {
        self.content = content
        glass = Glass.makeMenuPanel(content: content, cornerRadius: style.cornerRadius)
        // The content sizes itself (``ExtensionsMenuView/update(_:)``) and the panel follows
        // it; resizing it with the card as well applied each change twice, so a bubble whose rows
        // changed while the card was another size opened shifted and clipped.
        content.autoresizingMask = []
        content.wantsLayer = true
        super.init(frame: content.frame)
        glass.translatesAutoresizingMaskIntoConstraints = true
        glass.autoresizingMask = [.width, .height]
        glass.frame = bounds
        addSubview(glass)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// The glass tint of the bubble's theme scope (the panel adopts the toolbar's scope), and Chrome's
    /// opaque surface (`kColorBubbleBackground`) over it in the card's corner.
    func applyColors() {
        performWithTheme {
            glass.applyTheme()
            content.layer?.backgroundColor = ExtensionsMenuStyle.chromeSurface?.cgColor
            content.layer?.cornerRadius = ExtensionsMenuStyle.standard.cornerRadius
            content.layer?.cornerCurve = .circular // Chrome rounds with circular arcs
        }
    }

    /// The card holds the keys when the bubble opens (no row highlighted until an arrow key).
    override var acceptsFirstResponder: Bool { true }
}
