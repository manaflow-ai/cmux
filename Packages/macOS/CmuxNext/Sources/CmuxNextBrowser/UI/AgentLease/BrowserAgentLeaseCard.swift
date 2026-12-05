import AppKit
import CmuxNextDesign

/// The agent's mark on a page it holds, centered at the top of the page on the window's overlay
/// host (``PageFloatingOverlays``, above Chromium pages too), in the toasts' one glass:
///
/// - The agent drives, pointer elsewhere: a quiet badge, the agent's color dot and name.
/// - The agent drives, pointer on the page (or the person's input was kept off it): "a12 is using
///   this tab" and one button, Take Over. Escape and every other key do nothing to the page.
/// - The person holds the tab: one button, "Hand Back to a12"; while the agent waits for it,
///   "a12 is waiting for this tab" and Hand Back.
///
/// It never takes focus. Its buttons run the person's lease actions (``BrowserAgentLeaseBoard``).
final class BrowserAgentLeaseCard: NSView {
    enum Mode: Equatable {
        case badge
        case takeOver
        case handBack
        case agentWaits
    }

    struct Content: Equatable {
        var agent: String
        var color: NSColor
        var mode: Mode
    }

    var onTakeOver: (() -> Void)?
    var onHandBack: (() -> Void)?

    private(set) var content: Content?
    /// The board's refused-input count this card has answered (``answerRefusedInput()``).
    var answeredRefusals = 0
    /// The tab whose refusals `answeredRefusals` counts: the chrome's one card serves each tab it shows.
    var answeredTab: String?
    private let glass: OverlaySurfaceView
    private let row = NSStackView()
    private let dot = NSView()
    private let label = ThemedLabel(labelWithString: "")
    private var button: CmuxToastButton?
    private static let dotSide: CGFloat = 7

    init() {
        let height = CmuxToastButton.height + Metrics.space2 * 2
        glass = Glass.makeSurface(toastOf: .shared, cornerRadius: height / 2) // concentric-allow: a capsule, half its height
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        let body = NSView()
        body.translatesAutoresizingMaskIntoConstraints = true
        body.autoresizingMask = [.width, .height]
        body.frame = glass.contentView.bounds
        glass.contentView.addSubview(body)
        addSubview(glass)
        dot.wantsLayer = true
        dot.layer?.cornerRadius = Self.dotSide / 2
        dot.translatesAutoresizingMaskIntoConstraints = false
        label.font = Typography.cardBody
        label.lineBreakMode = .byTruncatingTail
        // Above its hugging (250), under the page's sides (required): the card is as wide as its words,
        // and only a page too narrow for them cuts them. At 250 the two tied and the card kept the
        // badge's width when it opened, its words cut to "i".
        label.setContentCompressionResistancePriority(.defaultHigh - 1, for: .horizontal)
        label.themeColor = { Palette.toastText(.primary, reduceTransparency: .shared) }
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = Metrics.space3
        row.translatesAutoresizingMaskIntoConstraints = false
        row.addArrangedSubview(dot)
        row.addArrangedSubview(label)
        body.addSubview(row)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: height),
            dot.widthAnchor.constraint(equalToConstant: Self.dotSide),
            dot.heightAnchor.constraint(equalToConstant: Self.dotSide),
            row.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: height / 2 - Self.dotSide / 2),
            row.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -Metrics.space2),
            row.centerYAnchor.constraint(equalTo: body.centerYAnchor),
        ])
        castShadow()
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("cmux.browser.agentLease")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var mouseDownCanMoveWindow: Bool { false }

    /// Shows `content`; the same content changes nothing.
    func show(_ content: Content) {
        let old = self.content
        guard content != old else { return }
        self.content = content
        dot.layer?.backgroundColor = content.color.cgColor
        let text: String? = switch content.mode {
        case .badge: content.agent
        case .takeOver: Strings.agentLeaseUsing(content.agent)
        case .handBack: nil
        case .agentWaits: Strings.agentLeaseWaiting(content.agent)
        }
        label.stringValue = text ?? ""
        label.isHidden = text == nil
        setAccessibilityLabel(text ?? Strings.agentLeaseHandBack(content.agent))
        let title: String? = switch content.mode {
        case .badge: nil
        case .takeOver: Strings.agentLeaseTakeOver
        case .handBack: Strings.agentLeaseHandBack(content.agent)
        case .agentWaits: Strings.agentLeaseHandBackShort
        }
        if old?.mode != content.mode || button?.title != title { setButton(title, mode: content.mode) }
        // A badge's trailing edge mirrors its dot's room; a button sits the card's padding from it.
        row.edgeInsets.right = button == nil ? Metrics.space3 : 0
    }

    /// The person's input was kept off the page: the card shakes once, as a refused login does, so the
    /// eye finds Take Over (the overlays' Motion gate: nothing moves under Reduce Motion or calm mode).
    func answerRefusedInput() {
        guard let layer, let shake = Motion.overlays.shakeAnimation(amplitude: 5) else { return }
        layer.add(shake, forKey: "refused")
    }

    private func setButton(_ title: String?, mode: Mode) {
        button?.removeFromSuperview()
        button = nil
        guard let title else { return }
        let made = CmuxToastButton(style: mode == .takeOver ? .filled : .action, title: title,
                                   target: self, action: mode == .takeOver ? #selector(takeOver) : #selector(handBack))
        made.concentricRadius = CmuxToastButton.height / 2
        made.setAccessibilityIdentifier(mode == .takeOver ? "cmux.browser.agentLease.takeOver" : "cmux.browser.agentLease.handBack")
        row.addArrangedSubview(made)
        button = made
    }

    @objc private func takeOver() { onTakeOver?() }
    @objc private func handBack() { onHandBack?() }

    /// The popups' one subtle shadow, behind the glass (the glass clips to its corners).
    private func castShadow() {
        let elevation = PopupStyle.elevation2
        layer?.masksToBounds = false
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = Float(elevation.alpha)
        layer?.shadowRadius = elevation.layerRadius
        layer?.shadowOffset = elevation.layerOffset()
    }

    override func layout() {
        super.layout()
        let radius = bounds.height / 2
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }
}

/// The agent's color around a page it drives: a thin inner line, the same color as its dot, that
/// never takes a click (input is kept off the page by ``BrowserAgentLeaseBoard``, not by this view).
/// While the pointer is on the page (its Take over card open), the page dims under the card, as the panes
/// around a zoomed pane do (Lawrence 2026-12-04): the person sees at once that the page takes no input.
final class BrowserAgentLeaseBorder: NSView {
    /// The dim: the window's ground, opaque, faded in to `Palette.zoomDim` (a glass window's clear pane
    /// fill would dim nothing).
    private let veil = NSView()

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.borderWidth = Metrics.lineWidth(2)
        setAccessibilityElement(false)
        veil.wantsLayer = true
        veil.alphaValue = 0
        veil.autoresizingMask = [.width, .height]
        addSubview(veil)
        applyVeilColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var color: NSColor = .clear {
        didSet { layer?.borderColor = color.withAlphaComponent(0.55).cgColor }
    }

    /// The page dims: the pointer is on it while the agent drives.
    var dimmed = false {
        didSet {
            guard dimmed != oldValue else { return }
            let amount = dimmed ? performWithTheme { Palette.zoomDim } : 0
            Motion.overlays.animate(.paneDim, in: self) { veil.animator().alphaValue = amount }
        }
    }

    override func layout() {
        super.layout()
        veil.frame = bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyVeilColor()
    }

    private func applyVeilColor() {
        performWithTheme { veil.layer?.backgroundColor = Palette.surfaceBackground.withAlphaComponent(1).cgColor }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
