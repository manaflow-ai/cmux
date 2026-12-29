import AppKit
import CmuxNextDesign
import QuartzCore

/// Thin gray load progress line under the toolbar.
final class ProgressLineView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let color: ColorKey
        let scale: CGFloat
    }

    let bar = CALayer()
    private var progress: Double = 0
    private var visible = false
    private var observation: ObservationLoop?
    private var appliedThemeKey: ThemeKey?
    var onLayoutBar: (@MainActor () -> Void)?
    var onUpdateColor: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        bar.actions = ["backgroundColor": NSNull()]
        layer?.addSublayer(bar)
        bar.anchorPoint = .zero
        bar.opacity = 0
        updateColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Follows `tab.loadProgress` only while `browser.showLoadingBar` is enabled, so default
    /// browser loads incur zero progress-bar observation wakes.
    ///
    /// Each pass reads the setting and the tab before it checks `isAwaitingTab` (a plain property, never tracked):
    /// a pass that returned before reading anything tracked would leave the loop armed on nothing, and the line
    /// would stop following the tab once the wait for a new tab ends. The chrome binds again when the same tab
    /// comes back from that wait, so what changed during it shows at once.
    func bind(tab: any BrowserTab, design: DesignSettings, isAwaitingTab: @escaping @MainActor () -> Bool) {
        observation?.cancel()
        observation = ObservationLoop { [weak self, weak tab] in
            guard let self else { return }
            let shows = design.browserShowsLoadingBar
            let progress = shows ? tab?.loadProgress : nil
            let loading = shows ? tab?.state.showsLoad : nil
            guard !isAwaitingTab() else { return }
            guard let progress, let loading else {
                self.set(progress: 0, visible: false)
                return
            }
            self.set(progress: progress, visible: loading)
        }
    }

    func set(progress: Double, visible: Bool) {
        // The chrome re-renders on any change of the tab's state (a title, a favicon); unchanged
        // progress opens no transaction and lays nothing out.
        guard progress != self.progress || visible != self.visible else { return }
        let wasVisible = self.visible
        self.progress = visible ? progress : (wasVisible ? 1 : 0)
        self.visible = visible
        let apply = {
            self.layoutBar()
            if visible {
                self.bar.opacity = 1
            } else if wasVisible {
                self.bar.opacity = 0
            }
        }
        // A bar that just appeared starts in place; later progress glides.
        if !wasVisible && visible {
            Motion.indicators.transaction(nil, apply)
        } else {
            Motion.indicators.transaction(spring: .move, in: window, apply)
        }
    }

    override func layout() {
        super.layout()
        let nextFrame = CGRect(x: 0, y: 0, width: bounds.width * progress, height: bounds.height)
        guard bar.frame != nextFrame else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        bar.frame = nextFrame
        CATransaction.commit()
        onLayoutBar?()
    }

    private func layoutBar() {
        let nextFrame = CGRect(x: 0, y: 0, width: bounds.width * progress, height: bounds.height)
        guard bar.frame != nextFrame else { return }
        bar.frame = nextFrame
        onLayoutBar?()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColor()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColor()
    }

    private func updateColor() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let color = Palette.focusRing.withAlphaComponent(0.8)
            let key = ColorKey(color).map { ThemeKey(color: $0, scale: scale) }
            if let key, appliedThemeKey == key { return }
            bar.backgroundColor = color.cgColor
            appliedThemeKey = key
            onUpdateColor?()
        }
    }
}
