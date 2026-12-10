import AppKit
import CmuxAgentBrands
import CmuxNextDesign

/// A harness's mark on Meet Chief's pill and in its picker: the brand's own drawing (`CmuxAgentBrands`), in its
/// colours where the brand has them (Claude, Gemini) and in the text's ink where it is one colour. A view, so the
/// ink follows the surface it sits on.
final class HomeChiefHarnessMark: NSView {
    private let image = NSImageView()
    private var dark = false
    private var tint = NSColor.labelColor
    /// The mark's side, in points.
    var side: CGFloat = 14 { didSet { if side != oldValue { redraw(); invalidateIntrinsicContentSize() } } }
    /// The harness (its acpmux id); nil draws nothing.
    var harness: String? { didSet { if harness != oldValue { redraw() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        image.imageScaling = .scaleProportionallyUpOrDown
        image.setAccessibilityElement(false)
        addSubview(image)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: side, height: side) }

    /// The ink of a one-colour mark, and whether the surface under it is dark (a coloured mark picks its variant).
    func applyInk(_ tint: NSColor, dark: Bool) { // theme-scoped
        guard tint != self.tint || dark != self.dark else { return }
        self.tint = tint
        self.dark = dark
        redraw()
    }

    private func redraw() {
        image.image = harness.flatMap { Self.image(for: $0, side: side, dark: dark) }
        image.contentTintColor = tint
    }

    override func layout() {
        super.layout()
        image.frame = bounds
    }

    /// The brands drawn in their own colours; the others take the text's ink.
    private static let coloured: Set<String> = ["claude", "gemini"]

    /// The mark of harness `id`, `side` points square: a template image for a one-colour brand.
    static func image(for id: String, side: CGFloat, dark: Bool) -> NSImage? {
        let brandID: AgentBrandID? = id == HomeChiefOnboardingEngine.particle ? .particle : AgentBrandCatalog.brand(for: id)
        guard let brandID, let spec = AgentBrandCatalog.spec(for: brandID)?.variant(forPointSize: Double(side)) else {
            return NSImage(systemSymbolName: "sparkle", accessibilityDescription: nil)
        }
        let colours = coloured.contains(brandID.rawValue)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            AgentBrandRenderer.draw(spec, in: context, rect: rect, style: colours ? .brand : .mono, dark: dark,
                                    monoColor: CGColor(gray: 0, alpha: 1), flipped: false) // colour-allow: the mono mark's template ink, tinted by the view
            return true
        }
        image.isTemplate = !colours
        image.accessibilityDescription = spec.name
        return image
    }
}
