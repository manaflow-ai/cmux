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

    /// Rust's answer as read from JSON; a missing field keeps the bar as it was (it fades, nothing else).
    public init(rd: [String: Any]) {
        autoHide = rd["autoHide"] as? Bool ?? true
        handle = rd["handle"] as? Bool ?? false
        pin = rd["pin"] as? Bool ?? false
        releaseReveals = rd["releaseReveals"] as? Bool ?? false
        leaveApart = rd["leaveApart"] as? Bool ?? false
    }

    /// The rules of reveal variant `reveal` (`fade`, `shown`, `handle`, `pin`, `best`; empty or unknown: `best`).
    public static func of(_ reveal: String) -> RemoteTopBarRules {
        RemoteTopBarRules(rd: RemoteRdUI.call("viewerLook.topBar", ["reveal": reveal]) as? [String: Any] ?? [:])
    }

    /// Whether a look A bar stays shown now (Rust's `viewerLook.toolbarPinned`): off a live session, over a card, while
    /// the pointer is at the top, when the variant never hides, or when the person kept it shown where a pin exists.
    /// Nil when Rust could not answer (the caller keeps the bar shown).
    public static func pinned(reveal: String, isLive: Bool, hasFrame: Bool, hasCard: Bool, pointerAtTop: Bool,
                              keptShown: Bool) -> Bool? {
        RemoteRdUI.call("viewerLook.toolbarPinned", [
            "look": "a", "isLive": isLive, "hasFrame": hasFrame, "hasCard": hasCard, "outage": false,
            "pointerAtTop": pointerAtTop, "reveal": reveal, "keptShown": keptShown,
        ]) as? Bool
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
    public static let size = CGSize(width: 44, height: 14)
    /// The bar comes back: a hover or a click on the handle.
    public var onReveal: () -> Void = {}
    /// The chevron's color (the viewer's secondary text color).
    public var tint: NSColor = .secondaryLabelColor {
        didSet { glyph.contentTintColor = tint }
    }
    private let glyph: NSImageView = {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: "chevron.compact.down", accessibilityDescription: nil)
        view.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: Typography.caption.pointSize, weight: .regular)
        view.imageScaling = .scaleNone
        view.setAccessibilityElement(false)
        return view
    }()
    private let surface = Glass.makeOverlayPanel(cornerRadius: RemoteTopBarHandle.size.height / 2, interactive: false,
                                                 tone: .neutralGlass(.transient))
    private var tracking: NSTrackingArea?

    public init(accessibilityIdentifier: String = "remote.toolbarHandle") {
        super.init(frame: CGRect(origin: .zero, size: Self.size))
        wantsLayer = true
        surface.translatesAutoresizingMaskIntoConstraints = true
        surface.autoresizingMask = [.width, .height]
        surface.frame = bounds
        addSubview(surface)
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
        surface.frame = bounds
        let size = glyph.intrinsicContentSize
        glyph.frame = CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                             width: size.width, height: size.height).integral
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    public override func mouseEntered(with event: NSEvent) { onReveal() }
    public override func mouseDown(with event: NSEvent) { onReveal() }
    public override func accessibilityPerformPress() -> Bool { onReveal(); return true }
}
