import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscriptCore

/// What covers the Metal half while a chat's place is pending (``AgentPaneMetalSide``): the page's colour in the
/// appearance the pane has now. It recolours when that appearance changes, as the Metal view's palette does, so a pane
/// whose theme lands after the cover went up is not covered in the colour it was made in (verify on 7ca739a cold
/// launch: the Metal half was plain dark over a light page until its place was decided).
final class AgentPaneMetalCover: NSView {
    private let page: (_ dark: Bool) -> RGBA

    /// `page`: the page's colour, dark or light (the presenter's palette background).
    init(page: @escaping (_ dark: Bool) -> RGBA) {
        self.page = page
        super.init(frame: .zero)
        wantsLayer = true
        isHidden = true
        match()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        match()
    }

    /// Fills with the page's colour in the cover's appearance.
    func match() { layer?.backgroundColor = page(Self.isDark(self)).cgColor }

    /// Whether `view` draws dark now (the Metal view's own test, `MetalTranscriptNSView.updatePalette`).
    static func isDark(_ view: NSView) -> Bool {
        view.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
    }
}
#endif
