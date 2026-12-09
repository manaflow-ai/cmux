import AppKit
import CmuxAgentBrands

/// A harness's brand mark for Meet Chief's pill and the model pickers: Claude's orange and Antigravity's Gemini star
/// in their own colours, the others as a template the caller tints (`currentColor`).
enum HomeChiefHarnessMark {
    /// The harnesses whose mark draws in the brand's own colours.
    private static let colouredMarks: Set<String> = ["claude", "gemini"]

    /// `id`'s mark, `side` points square, for a `dark` or light surface.
    @MainActor
    static func image(for id: String, side: CGFloat, dark: Bool) -> NSImage? {
        let brandID: AgentBrandID? = id == HomeChiefOnboardingEngine.particle ? .particle : AgentBrandCatalog.brand(for: id)
        guard let brandID, let spec = AgentBrandCatalog.spec(for: brandID)?.variant(forPointSize: Double(side)) else {
            return NSImage(systemSymbolName: "sparkle", accessibilityDescription: nil)
        }
        let coloured = colouredMarks.contains(brandID.rawValue)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            AgentBrandRenderer.draw(spec, in: context, rect: rect, style: coloured ? .brand : .mono, dark: dark,
                                    monoColor: CGColor(gray: 0, alpha: 1), flipped: false) // colour-allow: the mono mark's template ink, tinted by its view
            return true
        }
        image.isTemplate = !coloured
        image.accessibilityDescription = spec.name
        return image
    }
}
