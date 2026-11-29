import AppKit
public import CmuxNextDesign

/// How look A's floating bar comes back once it fades while live (Debug Settings `macScreen.topBarReveal`). Leo
/// 2026-11-29: "i feel like the buttons are placed kinda funkily, idk how to get the top bar to appear when i want it".
/// Before, the bar faded after 2.5 s and came back only when the pointer found an invisible 40 pt band at the pane's
/// top (4 pt while controlling): nothing on screen said it was there. Rust's `viewerLook.topBar` decides each variant.
public nonisolated enum MacScreenTopBarReveal: String, Sendable, CaseIterable, Hashable, TunableChoice {
    /// V1: the bar as it was: it fades, and an unmarked band at the top brings it back.
    case fade
    /// V2: the bar never hides.
    case shown
    /// V3: a small handle stays at the top center while the bar is hidden; a hover or a click brings it back.
    case handle
    /// V4: More › Keep Toolbar Shown, and releasing the keyboard (⌃⌥⎋) brings the bar back.
    case pin
    /// The default: the handle, the pin and the release reveal together, and Disconnect set apart from the other controls.
    case best

    public var tunableTitle: String {
        switch self {
        case .fade: "Fade (before): an unmarked band at the top brings the bar back"
        case .shown: "Always shown: the bar never hides"
        case .handle: "Handle: a small handle at the top brings the bar back"
        case .pin: "Pin: Keep Toolbar Shown in More, ⌃⌥⎋ brings the bar back"
        case .best: "Best of all (default): handle, pin, ⌃⌥⎋ reveal, Disconnect apart"
        }
    }

    /// What this variant does, as Rust's `viewerLook.topBar` answers it (asked once per variant).
    @MainActor var rules: MacScreenTopBarRules { Self.rdRules[self] ?? MacScreenTopBarRules(rd: [:]) }

    @MainActor private static let rdRules: [MacScreenTopBarReveal: MacScreenTopBarRules] = Dictionary(
        uniqueKeysWithValues: allCases.map { reveal in
            let answer = RdUI.call("viewerLook.topBar", ["reveal": reveal.rawValue]) as? [String: Any]
            return (reveal, answer.map(MacScreenTopBarRules.init(rd:)) ?? reveal.pinnedFFIRules)
        }
    )

    /// What Rust's `top_bar` answers, for an app FFI pin from before `viewerLook.topBar` (cmux#67606 lands the Swift
    /// beside the Rust; the pin moves after a base push). Deleted with the re-pin that carries the op.
    var pinnedFFIRules: MacScreenTopBarRules {
        switch self {
        case .fade: MacScreenTopBarRules(autoHide: true, handle: false, pin: false, releaseReveals: false, leaveApart: false)
        case .shown: MacScreenTopBarRules(autoHide: false, handle: false, pin: false, releaseReveals: false, leaveApart: false)
        case .handle: MacScreenTopBarRules(autoHide: true, handle: true, pin: false, releaseReveals: false, leaveApart: false)
        case .pin: MacScreenTopBarRules(autoHide: true, handle: false, pin: true, releaseReveals: true, leaveApart: false)
        case .best: MacScreenTopBarRules(autoHide: true, handle: true, pin: true, releaseReveals: true, leaveApart: true)
        }
    }
}

/// Rust's `TopBar`: how a fading bar comes back and how its buttons sit.
nonisolated struct MacScreenTopBarRules: Equatable, Sendable {
    var autoHide: Bool
    var handle: Bool
    var pin: Bool
    var releaseReveals: Bool
    var leaveApart: Bool

    init(autoHide: Bool, handle: Bool, pin: Bool, releaseReveals: Bool, leaveApart: Bool) {
        self.autoHide = autoHide; self.handle = handle; self.pin = pin
        self.releaseReveals = releaseReveals; self.leaveApart = leaveApart
    }

    init(rd: [String: Any]) {
        autoHide = rd["autoHide"] as? Bool ?? true
        handle = rd["handle"] as? Bool ?? false
        pin = rd["pin"] as? Bool ?? false
        releaseReveals = rd["releaseReveals"] as? Bool ?? false
        leaveApart = rd["leaveApart"] as? Bool ?? false
    }
}

/// The handle a hidden bar leaves at the top center of the pane: a short glass capsule with a chevron, which says the
/// bar is there and brings it back on a hover or a click. Reusable by any viewer that hides a top bar (`onReveal`).
@MainActor
final class MacScreenTopBarHandle: MacScreenThemedView {
    static let size = CGSize(width: 44, height: 14)
    /// The bar comes back: a hover or a click on the handle.
    var onReveal: () -> Void = {}
    private let glyph = MacScreenGlyph("chevron.compact.down", font: MacScreenType.caption, ink: \.secondary)
    private let surface = MacScreenLookA.glass(cornerRadius: MacScreenTopBarHandle.size.height / 2)
    private var tracking: NSTrackingArea?

    init() {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        wantsLayer = true
        surface.frame = bounds
        addSubview(surface)
        glyph.translatesAutoresizingMaskIntoConstraints = true
        addSubview(glyph)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(L.t("macScreen.toolbar.showToolbar", "Show Toolbar"))
        setAccessibilityIdentifier("macScreen.toolbarHandle")
        themedToolTip = L.t("macScreen.toolbar.showToolbar", "Show Toolbar")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        surface.frame = bounds
        let size = glyph.intrinsicContentSize
        glyph.frame = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                             width: size.width, height: size.height).integral
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onReveal() }
    override func mouseDown(with event: NSEvent) { onReveal() }
    override func accessibilityPerformPress() -> Bool { onReveal(); return true }
}
