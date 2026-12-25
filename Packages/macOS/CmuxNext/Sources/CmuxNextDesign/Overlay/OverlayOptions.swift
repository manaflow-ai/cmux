public import AppKit

/// The named layers above the content, bottom to top: content (page
/// windows) < pane chrome < `.pane` overlays < the sidebar (an occluder) <
/// `.window` overlays < `.modal` overlays.
public enum OverlayLayer: Equatable, Sendable {
    /// Inside one pane: clipped to `clip` (window coordinates) minus every
    /// occluder (the sidebar).
    case pane(clip: NSRect)
    case window
    case modal
}

/// How an overlay presented by `WindowOverlayHost` behaves.
public struct OverlayOptions: Equatable, Sendable {
    public enum Kind: String, Sendable {
        /// Near the anchor, never takes the mouse (a tooltip).
        case tooltip
        /// Next to the anchor (a hover card, a suggestion list, page info).
        case popover
        /// Bottom center of the window (or of the anchor).
        case toast
        /// At the anchor's bottom-left corner.
        case menu
        /// At the anchor's origin, never takes the mouse.
        case dragGhost
        /// Centered in the window (or on the anchor).
        case dialog
        /// Exactly at the anchor's origin, never clamped, and takes the mouse:
        /// a part of a control drawn on the host (the omnibar's suggestion
        /// card continuing its bar).
        case attached
    }

    public var kind: Kind
    /// Window coordinates (AppKit, bottom-left origin). Nil: the kind's default place.
    public var anchor: NSRect?
    /// A page that draws its own scrim needs the exact anchor origin, while
    /// keeping the host's dialog animation and focus handling.
    package var pinsToAnchor = false
    /// Focus trap: the overlay takes the keyboard, Tab cycles inside it, and
    /// the previous first responder comes back when it is dismissed. Clicks
    /// anywhere in the window are blocked, or only inside `modalRegion` when
    /// it is set (a tab dialog: a click outside gives the keyboard back to
    /// the window, a click inside takes it again).
    public var isModal: Bool
    /// Escape (`cancelOperation`) dismisses it.
    public var dismissOnEscape: Bool
    /// A scrim over the whole window, pages included.
    public var dimsContent: Bool
    /// The overlay itself never takes the mouse (clicks reach what is below).
    public var passesThroughClicks: Bool
    /// Window coordinates: mouse input inside this rect is blocked (a
    /// tab-region modal), the rest of the window stays usable.
    public var modalRegion: NSRect?
    /// The overlay content's own coordinates: an overlay that takes clicks takes them only here, not across
    /// its whole frame (a tab dialog's card, in a region grown past a narrow tab); empty takes none.
    /// ``modalRegion`` still blocks. Placed where the host put the content, which it may clamp inside the window.
    public var mouseRect: NSRect?
    /// Nil: `.modal` for dialogs, `.window` otherwise (`effectiveLayer`).
    public var layer: OverlayLayer?
    /// A dialog that stays at its transparent first frame until ``OverlayHandle/beginEntrance()``: its
    /// content draws in the panel first (a web page paints its card), then fades in drawn.
    public var holdsEntrance = false
    /// The content keeps its own `alphaValue` from the first frame (a card that waits clear until it
    /// measured itself, then fades itself in). Off: it shows at full opacity, also when it is presented
    /// again while its close was fading out.
    public var keepsContentAlpha = false

    public var effectiveLayer: OverlayLayer { layer ?? (kind == .dialog ? .modal : .window) }

    public init(kind: Kind, anchor: NSRect? = nil, isModal: Bool = false, dismissOnEscape: Bool = false,
                dimsContent: Bool = false, passesThroughClicks: Bool? = nil, modalRegion: NSRect? = nil,
                layer: OverlayLayer? = nil) {
        self.layer = layer
        self.kind = kind
        self.anchor = anchor
        self.isModal = isModal
        self.dismissOnEscape = dismissOnEscape
        self.dimsContent = dimsContent
        self.passesThroughClicks = passesThroughClicks ?? (kind == .tooltip || kind == .dragGhost)
        self.modalRegion = modalRegion
    }

    /// A tooltip at `anchor`.
    public static func tooltip(at anchor: NSRect) -> OverlayOptions { OverlayOptions(kind: .tooltip, anchor: anchor) }

    /// A modal dialog: focus trap, Escape dismisses, scrim.
    public static func dialog(dimsContent: Bool = true) -> OverlayOptions {
        OverlayOptions(kind: .dialog, isModal: true, dismissOnEscape: true, dimsContent: dimsContent)
    }
}

/// One presented overlay. Dismissing it (or its host closing) calls `onDismiss` once.
@MainActor
public final class OverlayHandle {
    public var onDismiss: (() -> Void)?
    /// The window resized, moved, changed screen or entered or left full screen, after the host
    /// placed its overlays again. The host's one observer of its window calls it, so an overlay
    /// that sizes itself from the window (a toast's detail cap) needs no observer of its own.
    public var onWindowGeometryChange: (() -> Void)?
    public private(set) var isDismissed = false
    weak var host: WindowOverlayHost?

    /// A later confirmation dialog owns keyboard input until it closes.
    package var isTopModal: Bool {
        host?.handles.last(where: { $0.options.isModal }) === self
    }

    /// Deliver the key that reactivated the host to its child panel once.
    package func forwardKeyDown(_ event: NSEvent, to panel: NSWindow) {
        guard isTopModal, panel === content.window else { return }
        panel.sendEvent(WindowOverlayHost.retargeted(event, to: panel))
    }
    /// The scrim and mid-close resume state of a dialog whose entrance waits (``OverlayOptions/holdsEntrance``).
    var heldEntrance: (scrim: NSView?, waiting: Bool, closing: Bool, fromOpacity: Float?) = (nil, false, false, nil)
    let id: Int
    /// The clip of a `.pane` overlay (its pane minus the occluders).
    var clipView: OverlayClipView?
    /// Clears the host's region cache when the content resizes on its own.
    var frameObserver: (any NSObjectProtocol)?
    /// The content's own `postsFrameChangedNotifications`, set back on dismiss.
    var contentPostedFrameChanges = false
    var options: OverlayOptions
    let content: NSView

    init(id: Int, content: NSView, options: OverlayOptions, host: WindowOverlayHost) {
        self.id = id
        self.content = content
        self.options = options
        self.host = host
    }

    /// Whether the overlay still shows over `window`, so a caller can move or refill it in place instead of dismissing
    /// and presenting it again: not dismissed, presented by `window`'s own host, and its content in either backend of
    /// that host, on the window itself (in-tree pages, ``WindowOverlayHost/isRootInWindow``) or in the host's panel
    /// above it. A check for the panel alone (`content.window?.parent === window`) is false in-window, and the omnibar's
    /// suggestion card was presented again, fading in from clear, on every typed key.
    public func isShown(over window: NSWindow) -> Bool {
        guard !isDismissed, host?.window === window, let shownIn = content.window else { return false }
        return shownIn === window || shownIn.parent === window
    }

    /// A held dialog's content has drawn: it fades in now. Nothing for one that did not hold or ended.
    public func beginEntrance() {
        guard heldEntrance.waiting, !isDismissed else { return }
        let held = heldEntrance
        heldEntrance = (nil, false, false, nil)
        host?.animateIn(content, scrim: held.scrim, closing: held.closing, fromOpacity: held.fromOpacity)
    }

    /// Moves the overlay to a new anchor (window coordinates).
    public func update(anchor: NSRect) {
        options.anchor = anchor
        host?.layout(self)
    }

    /// Moves the overlay and its blocked region (a tab dialog after a tab resize), and where it takes clicks.
    public func update(anchor: NSRect, modalRegion: NSRect?, mouseRect: NSRect?) {
        options.anchor = anchor
        options.modalRegion = modalRegion
        options.mouseRect = mouseRect
        host?.layout(self)
        host?.onBlockingChange?()
    }

    /// A `.pane` overlay's pane moved or resized (window coordinates).
    public func update(paneClip clip: NSRect) {
        guard case .pane = options.effectiveLayer else { return }
        options.layer = .pane(clip: clip)
        host?.layout(self)
    }

    /// From now on clicks pass through the overlay to what is below (it
    /// is fading out: the page under it gets the next click at once).
    public func stopTakingMouse() {
        guard !options.passesThroughClicks else { return }
        options.passesThroughClicks = true
        host?.cachedRegions = nil
        host?.updateMouseRouting()
    }

    /// From now on the overlay takes clicks again, in place: no dismiss and present, which moves
    /// its content to another view and makes a web page draw a blank frame (the cookie import
    /// card's first click, and its tab getting the keyboard back).
    public func startTakingMouse() {
        guard options.passesThroughClicks else { return }
        options.passesThroughClicks = false
        host?.cachedRegions = nil
        host?.updateMouseRouting()
    }

    /// Hides the overlay where it is, or shows it again, and takes no clicks while hidden: a card
    /// that waits off screen keeps its place and its drawn content for when it shows again.
    public func setHiddenInPlace(_ hidden: Bool) {
        let view = clipView ?? content
        guard view.isHidden != hidden else { return }
        view.isHidden = hidden
        host?.cachedRegions = nil
        host?.updateMouseRouting()
    }

    public func dismiss() {
        guard !isDismissed else { return }
        isDismissed = true
        onWindowGeometryChange = nil
        host?.remove(self)
        let callback = onDismiss
        onDismiss = nil
        callback?()
    }
}
