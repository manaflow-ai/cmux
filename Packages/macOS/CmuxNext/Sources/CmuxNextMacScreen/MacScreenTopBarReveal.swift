import AppKit
public import CmuxNextDesign
import CmuxNextRemoteView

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
        uniqueKeysWithValues: allCases.map { ($0, MacScreenTopBarRules.of($0.rawValue)) }
    )

    /// What Rust's `top_bar` answers, for an app FFI pin from before `viewerLook.topBar` (cmux#67606 lands the Swift
    /// beside the Rust; the pin moves after a base push). Deleted with the re-pin that carries the op.
    var pinnedFFIRules: MacScreenTopBarRules { MacScreenTopBarRules.pinnedFFI(rawValue) }
}

/// Rust's `TopBar`, shared with Open Desktop's viewer (``RemoteTopBarRules``): how a fading bar comes back and how its
/// buttons sit.
typealias MacScreenTopBarRules = RemoteTopBarRules

/// The handle a hidden bar leaves at the top center of the pane: Open Desktop's shared handle (``RemoteTopBarHandle``),
/// in Mac Screen's theme, under Mac Screen's identifier and label.
@MainActor
final class MacScreenTopBarHandle: MacScreenThemedView {
    static let size = RemoteTopBarHandle.size
    /// The bar comes back: a hover or a click on the handle.
    var onReveal: () -> Void {
        get { handle.onReveal }
        set { handle.onReveal = newValue }
    }
    private let handle = RemoteTopBarHandle(accessibilityIdentifier: "macScreen.toolbarHandle")

    init() {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        handle.frame = bounds
        handle.autoresizingMask = [.width, .height]
        handle.setAccessibilityLabel(L.t("macScreen.toolbar.showToolbar", "Show Toolbar"))
        handle.themedToolTip = L.t("macScreen.toolbar.showToolbar", "Show Toolbar")
        addSubview(handle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isFlipped: Bool { true }

    /// The pane's overlay hands a click inside the handle to this view: it is the handle's click.
    override func mouseDown(with event: NSEvent) { handle.onReveal() }

    override func colorsChanged() {
        handle.tint = colors.secondary
        handle.fill = colors.popup.withAlphaComponent(0.92)
        handle.edge = colors.separator
        super.colorsChanged()
    }
}
