public import AppKit
import CCmuxRdFFI
import CmuxNextDesign

/// How a viewer's top bar that fades while live comes back, and how its buttons sit: Rust's `viewerLook.topBar`
/// (crate cmux-rd-ffi, `ui/viewer_look.rs`). One answer for both viewers, Screen Sharing's floating bar and Open
/// Desktop's pill, so they act alike. Leo 2026-11-29: "idk how to get the top bar to appear when i want it".
public nonisolated struct RemoteTopBarRules: Equatable, Sendable {
    /// The bar fades out while live and idle (false: it never hides).
    public var autoHide: Bool
    /// A small handle stays at the top center while the bar is hidden; a hover or a click brings the bar back.
    public var handle: Bool
    /// More offers Keep Toolbar Shown.
    public var pin: Bool
    /// Releasing the keyboard (⌃⌥⎋) brings the bar back.
    public var releaseReveals: Bool
    /// The session's end button sits apart from the other controls, so a click meant for More never ends it.
    public var leaveApart: Bool

    public init(autoHide: Bool, handle: Bool, pin: Bool, releaseReveals: Bool, leaveApart: Bool) {
        self.autoHide = autoHide; self.handle = handle; self.pin = pin
        self.releaseReveals = releaseReveals; self.leaveApart = leaveApart
    }

    /// Rust's answer as read from JSON; a missing field keeps the bar as it was (it fades, nothing else).
    public init(rd: [String: Any]) {
        autoHide = rd["autoHide"] as? Bool ?? true
        handle = rd["handle"] as? Bool ?? false
        pin = rd["pin"] as? Bool ?? false
        releaseReveals = rd["releaseReveals"] as? Bool ?? false
        leaveApart = rd["leaveApart"] as? Bool ?? false
    }

    /// The rules of reveal variant `reveal` (`fade`, `shown`, `handle`, `pin`, `best`; empty or unknown: `best`).
    /// An app FFI pin from before `viewerLook.topBar` answers nothing; then ``pinnedFFI(_:)`` stands in.
    public static func of(_ reveal: String) -> RemoteTopBarRules {
        (RemoteRdUI.call("viewerLook.topBar", ["reveal": reveal]) as? [String: Any]).map(RemoteTopBarRules.init(rd:))
            ?? pinnedFFI(reveal)
    }

    /// What Rust's `top_bar` answers, for an app FFI pin from before `viewerLook.topBar` (cmux#67606 lands the Swift
    /// beside the Rust; the pin moves after a base push). Deleted with the re-pin that carries the op.
    public static func pinnedFFI(_ reveal: String) -> RemoteTopBarRules {
        switch reveal {
        case "fade": RemoteTopBarRules(autoHide: true, handle: false, pin: false, releaseReveals: false, leaveApart: false)
        case "shown": RemoteTopBarRules(autoHide: false, handle: false, pin: false, releaseReveals: false, leaveApart: false)
        case "handle": RemoteTopBarRules(autoHide: true, handle: true, pin: false, releaseReveals: false, leaveApart: false)
        case "pin": RemoteTopBarRules(autoHide: true, handle: false, pin: true, releaseReveals: true, leaveApart: false)
        default: RemoteTopBarRules(autoHide: true, handle: true, pin: true, releaseReveals: true, leaveApart: true)
        }
    }

    /// Whether a look A bar stays shown now (Rust's `viewerLook.toolbarPinned`): off a live session, over a card, while
    /// the pointer is at the top, when the variant never hides, or when the person kept it shown where a pin exists.
    /// Nil when Rust could not answer (the caller keeps the bar shown).
    public static func pinned(reveal: String, isLive: Bool, hasFrame: Bool, hasCard: Bool, pointerAtTop: Bool,
                              keptShown: Bool) -> Bool? {
        let pinned = RemoteRdUI.call("viewerLook.toolbarPinned", [
            "look": "a", "isLive": isLive, "hasFrame": hasFrame, "hasCard": hasCard, "outage": false,
            "pointerAtTop": pointerAtTop, "reveal": reveal, "keptShown": keptShown,
        ]) as? Bool
        // The reveal's own pins, as Screen Sharing reads them: an older FFI pin ignores the reveal and kept keys.
        let rules = of(reveal)
        let revealPins = !rules.autoHide || (rules.pin && keptShown)
        return pinned.map { $0 || revealPins }
    }
}

/// One JSON op of the rd app rules (`cmux_rd_ui_call`): `{"op", "args"}` in, its `ok` value out (nil on an `err`).
nonisolated enum RemoteRdUI {
    static func call(_ op: String, _ args: [String: Any]) -> Any? {
        guard let request = try? JSONSerialization.data(withJSONObject: ["op": op, "args": args]) else { return nil }
        var out: UnsafeMutablePointer<UInt8>?
        var length = 0
        let code = request.withUnsafeBytes { raw in
            cmux_rd_ui_call(raw.baseAddress?.assumingMemoryBound(to: UInt8.self), raw.count, &out, &length)
        }
        guard code == 0, let out else { return nil }
        defer { cmux_rd_ui_free(out, length) }
        let reply = (try? JSONSerialization.jsonObject(with: Data(bytes: out, count: length))) as? [String: Any]
        return reply?["ok"]
    }
}

/// The handle a hidden top bar leaves at the top center of a viewer: a short glass capsule with a chevron, which says
/// the bar is there and brings it back on a hover or a click (`onReveal`). Screen Sharing and Open Desktop share it.
public final class RemoteTopBarHandle: NSView {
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

    private struct CapsuleKey: Equatable {
        let fill: ColorKey
        let edge: ColorKey
        let scale: CGFloat
    }

    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let glyphSize: CGSize
    }

    public static let size = CGSize(width: 44, height: 14)
    /// The bar comes back: a hover or a click on the handle.
    public var onReveal: () -> Void = {}
    /// The chevron's color (the viewer's secondary text color).
    public var tint: NSColor = .secondaryLabelColor {
        didSet { if tint != oldValue { glyph.contentTintColor = tint } }
    }
    private let glyph: NSImageView = {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: "chevron.compact.down", accessibilityDescription: nil)
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: Typography.caption.pointSize, weight: .regular)
        view.imageScaling = .scaleNone
        view.setAccessibilityElement(false)
        return view
    }()
    /// The capsule's fill and edge (the viewer's raised fill and separator). Drawn on the handle's own layer: a glass
    /// backdrop here blanked the whole pane in window captures (the viewer gallery's faded states, 2026-11-29).
    public var fill: NSColor = NSColor.black.withAlphaComponent(0.55) {
        didSet { if fill != oldValue { paintCapsule() } }
    }
    public var edge: NSColor = .separatorColor {
        didSet { if edge != oldValue { paintCapsule() } }
    }
    private var tracking: NSTrackingArea?
    private(set) var cachedGlyphSize: (scale: CGFloat, size: NSSize)?
    private var appliedCapsuleKey: CapsuleKey?
    private var appliedLayoutKey: LayoutKey?
    var onPaintCapsule: (@MainActor () -> Void)?
    var onLayoutPass: (@MainActor () -> Void)?

    public init(accessibilityIdentifier: String = "remote.toolbarHandle") {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        wantsLayer = true
        layer?.cornerRadius = Self.size.height / 2
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        paintCapsule()
        glyph.contentTintColor = tint
        addSubview(glyph)
        let title = RemoteViewStrings.showToolbar
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        setAccessibilityIdentifier(accessibilityIdentifier)
        themedToolTip = title
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    public override var isFlipped: Bool { true }

    public override func layout() {
        super.layout()
        let scale = window?.backingScaleFactor ?? 2
        let size: NSSize
        if let cached = cachedGlyphSize, cached.scale == scale {
            size = cached.size
        } else {
            size = glyph.intrinsicContentSize
            cachedGlyphSize = (scale, size)
        }
        let key = LayoutKey(bounds: bounds, glyphSize: size)
        if appliedLayoutKey == key { return }
        let frame = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                           width: size.width, height: size.height).integral
        if glyph.frame != frame { glyph.frame = frame }
        appliedLayoutKey = key
        onLayoutPass?()
    }

    private func paintCapsule() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let key: CapsuleKey?
            if let fillKey = ColorKey(fill), let edgeKey = ColorKey(edge) {
                key = CapsuleKey(fill: fillKey, edge: edgeKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedCapsuleKey == key { return }
            layer?.backgroundColor = fill.cgColor
            layer?.borderColor = edge.cgColor
            appliedCapsuleKey = key
            onPaintCapsule?()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        paintCapsule()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        paintCapsule()
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        paintCapsule()
        needsLayout = true
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeInKeyWindow])
    }

    public override func mouseEntered(with event: NSEvent) { onReveal() }
    public override func mouseDown(with event: NSEvent) { onReveal() }
    public override func accessibilityPerformPress() -> Bool { onReveal(); return true }
}
