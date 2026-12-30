public import AppKit
import CmuxAgentCursorKit
import CmuxNextDesign
import CmuxNextIcons
import CmuxNextWakeups
import ImageIO
import QuartzCore

/// The live preview card of Computer Use in a terminal pane, the native twin of the agent chat's
/// card (webviews `ComputerUsePreviewCard.tsx`): while the agent running in this terminal drives an
/// app, a live view of that app's window at the pane's top-trailing corner, the agent's cursor
/// drawn where it acts; when its Computer Use ends, the last frame dims under a green check.
/// A drag on the body moves it anywhere inside the pane without resizing; dragging any edge or
/// corner resizes it while preserving aspect ratio; the expand button toggles between resting and
/// enlarged floating size (never taking over the whole pane); the close button dismisses it
/// permanently for the session with nothing left in its place. A done card stays ``doneLinger``
/// and then fades away by itself, as the agent chat's does (`COMPUTER_USE_PREVIEW_DONE_LINGER_MS`);
/// it comes back when the session runs again.
/// Where it sits, its size and whether it is hidden are the daemon's, per session (each card
/// carries them); the card keeps the person's own move until a card echoes it.
///
/// It only draws: what to show, when, and for which agent is cmux Computer Use's (the worker's
/// preview hub, routed by the App), and a frame's JPEG is decoded off the main thread.
public final class TerminalComputerUsePreview: NSView {
    /// One card as the worker's preview sends it (`computer-use-preview`'s `card`).
    public struct Card: Equatable, Sendable {
        public var session: String
        public var app: String
        public var done: Bool
        /// The newest frame, a `data:image/jpeg;base64,` URL.
        public var frame: String
        /// The agent's cursor as a fraction of the window (0...1 from the top left), and its clicks.
        public var pointer: CGPoint?
        public var clicks: Int
        /// Where the daemon keeps the card; nil from a daemon that keeps none.
        public var place: Place?
        /// The person hid the card: it shows as the chip.
        public var hidden: Bool

        public init(session: String, app: String, done: Bool, frame: String, pointer: CGPoint? = nil, clicks: Int = 0,
                    place: Place? = nil, hidden: Bool = false) {
            self.session = session
            self.app = app
            self.done = done
            self.frame = frame
            self.pointer = pointer
            self.clicks = clicks
            self.place = place
            self.hidden = hidden
        }

        /// The card of a preview line's `card` object; nil for none or a malformed one.
        public init?(json: [String: Any]?) {
            guard let json, let session = json["session"] as? String, !session.isEmpty,
                  let frame = json["frame"] as? String, frame.hasPrefix("data:image/") else { return nil }
            var pointer: CGPoint?
            var clicks = 0
            if let p = json["pointer"] as? [String: Any], let x = (p["x"] as? NSNumber)?.doubleValue,
               let y = (p["y"] as? NSNumber)?.doubleValue, (0...1).contains(x), (0...1).contains(y) {
                pointer = CGPoint(x: x, y: y)
                clicks = (p["click"] as? NSNumber)?.intValue ?? 0
            }
            var place: Place?
            if let p = json["place"] as? [String: Any], let x = (p["x"] as? NSNumber)?.doubleValue,
               let y = (p["y"] as? NSNumber)?.doubleValue {
                place = Place(x: x, y: y, size: (p["size"] as? String).flatMap(Size.init(rawValue:)) ?? .small)
            }
            self.init(session: session, app: json["app"] as? String ?? "", done: json["done"] as? Bool ?? false,
                      frame: frame, pointer: pointer, clicks: clicks, place: place, hidden: json["hidden"] as? Bool ?? false)
        }
    }

    /// The card's size: small, enlarged, or filling the pane.
    public enum Size: String, Equatable, Sendable {
        case small, large, full
    }

    /// Where the card sits: fractions of the room the pane leaves around it (`x` 0 at the leading
    /// edge, 1 at the trailing; `y` 0 at the top, 1 at the bottom), and its size.
    public struct Place: Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var size: Size

        /// The top-trailing corner, small: where the card sat before it could move.
        public init(x: Double = 1, y: Double = 0, size: Size = .small) {
            self.x = min(1, max(0, x))
            self.y = min(1, max(0, y))
            self.size = size
        }
    }

    /// The person's change to the card (a nil keeps its value).
    public struct Move: Equatable, Sendable {
        public var x: Double?
        public var y: Double?
        public var size: Size?

        public init(x: Double? = nil, y: Double? = nil, size: Size? = nil) {
            self.x = x
            self.y = y
            self.size = size
        }
    }

    /// The close button's fill: a dark translucent circle readable over a light or a dark window,
    /// as the agent chat's card draws it (`--cu-preview-close-fill`).
    static let closeFill = NSColor.black.withAlphaComponent(0.52)

    /// The small card's width; the enlarged one takes up to ``expandedFraction`` of the pane.
    public static let minWidth: CGFloat = 140
    public static let width: CGFloat = 180
    public static let expandedWidth: CGFloat = 560
    public static let expandedFraction: CGFloat = 0.6

    /// How long a done card stays (dimmed, with its check) before it goes by itself: the agent
    /// chat's `COMPUTER_USE_PREVIEW_DONE_LINGER_MS` (webviews computerUsePreview.ts), for parity.
    public static let doneLinger: Duration = .seconds(3)

    /// A press that moves less than this is a click, more a drag.
    static let dragSlop: CGFloat = 4
    /// Width of the invisible edge/corner resize hit zone in points.
    static let resizeMargin: CGFloat = 8

    /// Which edge or corner is being dragged to resize the card.
    enum ResizeEdge: Equatable {
        case n, s, e, w, nw, ne, sw, se
    }

    /// The person closed it: the App hides this session's card from now on.
    public var onClose: (@MainActor (_ session: String) -> Void)?
    /// The person dragged or resized the card.
    public var onMove: (@MainActor (_ session: String, _ move: Move) -> Void)?
    /// The card shown, nil while none.
    public private(set) var card: Card?
    /// Where the card sits: the daemon's place, with the person's move over it until echoed.
    public private(set) var place = Place()
    /// Manual width set by dragging an edge or corner; cleared on new session or expand toggle.
    public private(set) var customWidth: CGFloat?
    /// The person's move not yet echoed by a card.
    private var pending: Move?
    /// The person hid the card and no card said so yet (an old daemon never will).
    private var hiddenHere = false
    /// The done session whose linger ran out: hidden until it runs again.
    private var settled: String?
    private var fadeGeneration = 0; private var shadowPathCache = ShadowPathCache()
    /// The session of the done card whose linger is pending.
    private var linger: String?
    /// The linger's one-shot deadline; `lingerEnded` checks `linger` again, so a fire claimed before a reset is moot.
    private let lingerTimer = DemandTimer(owner: "terminal.computer-use-preview.linger")
    /// How long a done card stays here (tests shorten it).
    var lingerDuration: Duration = TerminalComputerUsePreview.doneLinger
    /// Dragging, manual resizing and the expand button (on by default). Off, the card is the top
    /// right card a click enlarges and the close button dismisses for the session; a place or
    /// hidden flag the daemon keeps is not drawn.
    public var movable = true {
        didSet {
            guard oldValue != movable else { return }
            sizeChanged()
            layoutContents()
            if gone { isHidden = true } else if isHidden, frameLayer.contents != nil { isHidden = false }
        }
    }
    /// The place drawn: ``place``, or with the controls off the top right at small or large.
    private var drawn: Place { movable ? place : Place(size: (place.size == .large || place.size == .full) ? .large : .small) }
    public var expanded: Bool { drawn.size == .large || drawn.size == .full }
    /// Full-pane takeover is retired: expand always renders as a bounded floating card.
    public var full: Bool { false }
    /// The person (or the daemon) dismissed the card: nothing remains in its place.
    private var hiddenCard: Bool { card != nil && (hiddenHere || card?.hidden == true) }
    /// Dismissed, or done and lingered out: completely hidden with no "Show Preview" chip left behind.
    private var gone: Bool { hiddenCard || (card != nil && settled == card?.session) }
    /// The width of the pane the card sits in (the host sets it on layout).
    var paneWidth: CGFloat = 800 { didSet { if oldValue != paneWidth { invalidateIntrinsicContentSize() } } }
    /// Where the card may go in its host: the pane less its margins and the find bar (the host
    /// sets it on layout).
    var area: CGRect = CGRect(x: 12, y: 12, width: 776, height: 576) {
        didSet { if oldValue.size != area.size, expanded || customWidth != nil { invalidateIntrinsicContentSize() } }
    }

    private let frameLayer = CALayer()
    private let dim = CALayer()
    /// The agent's cursor: the shared agent cursor (the one Computer Use draws on the desktop and
    /// browser use in the window), drawn at ``cursorScale`` as the window is, in `frameLayer`'s
    /// points divided by that scale.
    let agentCursor = AgentCursorKite(yDown: false)
    private var cursorPositioned = false
    private let badge = CAShapeLayer()
    private let checkmark = CAShapeLayer()
    private let closeButton = NSButton()
    private let fullButton = NSButton()
    private var aspect: CGFloat = 0.625
    private var decoding: String?

    /// The cursor's size in the card: the preview shows a scaled-down window.
    static let cursorScale: CGFloat = 0.6

    public init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.shadowOpacity = 0.28
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        frameLayer.masksToBounds = true
        frameLayer.cornerRadius = 10
        frameLayer.contentsGravity = .resizeAspectFill
        frameLayer.borderWidth = Metrics.lineWidth(1)
        dim.backgroundColor = NSColor.black.withAlphaComponent(0.45).cgColor
        dim.isHidden = true
        frameLayer.addSublayer(dim)
        agentCursor.root.transform = CATransform3DMakeScale(Self.cursorScale, Self.cursorScale, 1)
        agentCursor.root.isHidden = true
        frameLayer.addSublayer(agentCursor.root)
        badge.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 24, height: 24), transform: nil)
        badge.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
        badge.fillColor = NSColor.systemGreen.cgColor
        badge.strokeColor = NSColor.white.cgColor
        badge.lineWidth = 1.5
        badge.isHidden = true
        checkmark.path = Self.check
        checkmark.frame = badge.bounds
        checkmark.fillColor = nil
        checkmark.strokeColor = NSColor.white.cgColor
        checkmark.lineWidth = 2.2
        checkmark.lineCap = .round
        checkmark.lineJoin = .round
        badge.addSublayer(checkmark)
        frameLayer.addSublayer(badge)
        layer?.addSublayer(frameLayer)
        closeButton.image = NSImage.icon(.actionClose, size: 10)
        closeButton.contentTintColor = .white
        closeButton.bezelStyle = .circular
        closeButton.isBordered = false
        closeButton.wantsLayer = true
        closeButton.layer?.cornerRadius = 9 // radius-allow: an 18 pt circle (bezelStyle .circular) floating over the window preview, not a toolbar button
        closeButton.target = self
        closeButton.action = #selector(close)
        // On the press, as the card's own click: live, the release of a click on the card went
        // elsewhere, so a button acting on its release never acted (the expand button did nothing).
        closeButton.sendAction(on: .leftMouseDown)
        closeButton.setAccessibilityLabel(String(localized: "terminal.computerUsePreview.close", defaultValue: "Hide Preview", bundle: .localizedModule))
        addSubview(closeButton)
        fullButton.image = NSImage.icon(.viewExpand, size: 10)
        fullButton.contentTintColor = .white
        fullButton.bezelStyle = .circular
        fullButton.isBordered = false
        fullButton.wantsLayer = true
        fullButton.layer?.cornerRadius = 9 // radius-allow: the 18 pt circle beside the close button, the same chrome
        fullButton.target = self
        fullButton.action = #selector(toggleFull)
        fullButton.sendAction(on: .leftMouseDown)
        addSubview(fullButton)
        updateFullLabel()
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Shows `card` (nil hides it). A new frame shows once it decoded, so the card never blanks.
    public func show(_ card: Card?) {
        let previous = self.card
        self.card = card
        guard let card else {
            isHidden = true
            place = Place()
            customWidth = nil
            pending = nil
            hiddenHere = false
            settled = nil
            fadeGeneration += 1
            endLinger()
            Motion.withoutAnimation { animator().alphaValue = 1 }
            cursorPositioned = false
            agentCursor.body.removeAllAnimations()
            agentCursor.clearEffects()
            frameLayer.contents = nil
            decoding = nil
            superview?.needsLayout = true
            return
        }
        let before = place
        let sameSession = previous?.session == card.session
        if !sameSession {
            place = card.place ?? Place()
            customWidth = nil
            pending = nil
            hiddenHere = false
            cursorPositioned = false
            agentCursor.body.removeAllAnimations()
            agentCursor.clearEffects()
        } else if let echoed = card.place {
            if let pending, !Self.echoes(echoed, pending) {
                // A frame sent before the daemon had the person's move: keep the move.
            } else {
                pending = nil
                place = echoed
            }
        }
        if hiddenHere, card.hidden { hiddenHere = false }
        followDone(card)
        setAccessibilityLabel(Self.label(card))
        if card.frame != previous?.frame { decode(card.frame) }
        if place.size != before.size { sizeChanged() } else if place != before { superview?.needsLayout = true }
        let clicked = sameSession && card.clicks > (previous?.clicks ?? 0)
        if previous?.done != card.done || previous?.pointer != card.pointer || clicked {
            layoutContents(animateCursor: sameSession && previous?.pointer != card.pointer, clicked: clicked)
        }
        if gone {
            let wasHidden = isHidden; fadeGeneration += 1; isHidden = true; Motion.withoutAnimation { self.animator().alphaValue = 1 }; if !wasHidden { superview?.needsLayout = true }
        } else {
            fadeGeneration += 1
            if alphaValue < 1 || layer?.animation(forKey: "opacity") != nil { Motion.overlays.animate(.fadeIn, in: self) { self.animator().alphaValue = 1 } }
            if isHidden, frameLayer.contents != nil { isHidden = false }
        }
    }

    /// Starts the linger of a done card, or ends it (and shows the session again) when it runs
    /// again: the agent chat's `followDone` (computerUsePreview.ts).
    private func followDone(_ card: Card) {
        guard card.done else {
            endLinger()
            if settled == card.session { settled = nil }
            return
        }
        guard linger != card.session, settled != card.session else { return }
        endLinger()
        let session = card.session
        linger = session
        lingerTimer.schedule(after: lingerDuration) { @MainActor [weak self] in
            self?.lingerEnded(session)
        }
    }

    private func endLinger() {
        lingerTimer.cancel()
        linger = nil
    }

    /// The done card of `session` stayed its linger: it fades and goes until the session runs again.
    private func lingerEnded(_ session: String) {
        guard linger == session, card?.session == session, card?.done == true else { return }
        linger = nil
        settled = session
        guard !isHidden else { return }
        fadeGeneration += 1
        let gen = fadeGeneration
        // An unattached view has no Core Animation presentation tree. Motion accepts the fade,
        // but AppKit does not reliably deliver its completion until the view enters a window.
        // Settle it synchronously so an offscreen card reaches the same hidden state as a mounted one.
        if window == nil {
            Motion.withoutAnimation { self.animator().alphaValue = 0 }
            isHidden = true
            Motion.withoutAnimation { self.animator().alphaValue = 1 }
            superview?.needsLayout = true
            return
        }
        Motion.overlays.animate(.fadeOut, in: self, { self.animator().alphaValue = 0 }, completion: { [weak self] in
            // A card that ran again during the fade stays (``show(_:)`` retargeted its alpha back).
            guard let self, self.fadeGeneration == gen, self.settled == session, self.card?.session == session else { return }
            self.isHidden = true; Motion.withoutAnimation { self.animator().alphaValue = 1 }; self.superview?.needsLayout = true
        })
    }

    /// Whether the daemon's `place` has every part of the person's `move`.
    static func echoes(_ place: Place, _ move: Move) -> Bool {
        (move.x.map { abs($0 - place.x) < 0.0005 } ?? true) && (move.y.map { abs($0 - place.y) < 0.0005 } ?? true)
            && (move.size.map { $0 == place.size } ?? true)
    }

    /// The person's change: drawn now, sent to the App (unless `send` is off: a drag in progress,
    /// sent once on release), kept until a card echoes it. While a drag is in progress the card's
    /// place follows the pointer too, so a new frame's layout keeps the card under it instead of
    /// pulling it back to where the drag started (the drag jumped about with each frame).
    func move(_ change: Move, send: Bool = true) {
        guard let session = card?.session else { return }
        let before = place
        place = Place(x: change.x ?? place.x, y: change.y ?? place.y, size: change.size ?? place.size)
        pending = Move(x: change.x ?? pending?.x, y: change.y ?? pending?.y, size: change.size ?? pending?.size)
        if place.size != before.size { sizeChanged() } else if send { superview?.needsLayout = true }
        if send { onMove?(session, change) }
    }

    private func sizeChanged() {
        updateFullLabel()
        invalidateIntrinsicContentSize()
        superview?.needsLayout = true
    }

    private func updateFullLabel() {
        let enlarged = expanded || (customWidth.map { $0 > Self.width + 8 } ?? false)
        fullButton.setAccessibilityLabel(enlarged
            ? String(localized: "terminal.computerUsePreview.exitFullSize", defaultValue: "Exit Full Size", bundle: .localizedModule)
            : String(localized: "terminal.computerUsePreview.fullSize", defaultValue: "Full Size", bundle: .localizedModule))
    }

    /// The card's origin in its host for a card of `size`: its place in the room ``area`` leaves.
    func origin(for size: CGSize) -> CGPoint {
        let room = CGSize(width: max(0, area.width - size.width), height: max(0, area.height - size.height))
        // AppKit grows up: y 0 (the top) is the area's top edge.
        let place = drawn
        // Whole points: the host makes the frame integral, and a fractional origin grew the card by
        // a point on each axis (181 by 114 for 180 by 113).
        return CGPoint(x: (area.minX + CGFloat(place.x) * room.width).rounded(),
                       y: (area.maxY - size.height - CGFloat(place.y) * room.height).rounded())
    }

    /// The place of a card whose origin is `origin`: the inverse of ``origin(for:)``, clamped.
    func fractions(of origin: CGPoint, size: CGSize) -> (x: Double, y: Double) {
        let room = CGSize(width: max(0, area.width - size.width), height: max(0, area.height - size.height))
        let x = room.width > 0 ? (origin.x - area.minX) / room.width : place.x
        let y = room.height > 0 ? (area.maxY - size.height - origin.y) / room.height : place.y
        return (min(1, max(0, Double(x))), min(1, max(0, Double(y))))
    }

    private func decode(_ url: String) {
        decoding = url
        // task-owner: one frame's decode; a newer frame or a hide supersedes it (`decoding`).
        Task { [weak self] in
            let image = await Self.decoded(url)
            guard let self, self.decoding == url, let image else { return }
            self.decoding = nil
            let aspect = image.width > 0 ? CGFloat(image.height) / CGFloat(image.width) : self.aspect
            let resized = abs(aspect - self.aspect) > 0.001
            self.aspect = aspect
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.frameLayer.contents = image
            CATransaction.commit()
            if self.card != nil, !self.gone { self.isHidden = false }
            if resized { self.invalidateIntrinsicContentSize() }
            self.superview?.needsLayout = true
        }
    }

    /// The JPEG of a frame's data URL, decoded off the main thread.
    @concurrent nonisolated static func decoded(_ url: String) async -> CGImage? {
        image(fromDataURL: url)
    }

    nonisolated static func image(fromDataURL url: String) -> CGImage? {
        guard let comma = url.firstIndex(of: ","), let data = Data(base64Encoded: String(url[url.index(after: comma)...])),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    /// The widest the card may grow while staying inside ``area`` with its aspect ratio intact.
    private var maxWidthInArea: CGFloat {
        let safeAspect = max(aspect, 0.01)
        let byW = max(Self.minWidth, area.width)
        let byH = max(Self.minWidth, area.height / safeAspect)
        return max(Self.minWidth, min(byW, byH))
    }

    public override var intrinsicContentSize: NSSize {
        if let customWidth {
            let width = min(maxWidthInArea, max(Self.minWidth, customWidth))
            return NSSize(width: width.rounded(), height: (width * aspect).rounded())
        }
        let target = expanded ? min(Self.expandedWidth, max(Self.width, paneWidth * Self.expandedFraction)) : Self.width
        let width = min(maxWidthInArea, target)
        return NSSize(width: width.rounded(), height: (width * aspect).rounded())
    }

    public override var fittingSize: NSSize { intrinsicContentSize }

    private(set) var lastCursorRectKey: (bounds: CGRect, movable: Bool, hidden: Bool)?
    public override func layout() {
        super.layout(); layoutContents()
        let k = (bounds, movable, isHidden)
        if lastCursorRectKey?.bounds != k.0 || lastCursorRectKey?.movable != k.1 || lastCursorRectKey?.hidden != k.2 { lastCursorRectKey = k; window?.invalidateCursorRects(for: self) }
    }

    public override func resetCursorRects() {
        super.resetCursorRects()
        guard movable, !isHidden else { return }
        let m = Self.resizeMargin
        addCursorRect(CGRect(x: m, y: 0, width: max(0, bounds.width - 2 * m), height: m), cursor: .resizeUpDown)
        addCursorRect(CGRect(x: m, y: max(0, bounds.height - m), width: max(0, bounds.width - 2 * m), height: m), cursor: .resizeUpDown)
        addCursorRect(CGRect(x: 0, y: m, width: m, height: max(0, bounds.height - 2 * m)), cursor: .resizeLeftRight)
        addCursorRect(CGRect(x: max(0, bounds.width - m), y: m, width: m, height: max(0, bounds.height - 2 * m)), cursor: .resizeLeftRight)
        addCursorRect(bounds.insetBy(dx: m, dy: m), cursor: .openHand)
    }

    private func layoutContents(animateCursor: Bool = false, clicked: Bool = false) {
        if frameLayer.isHidden { frameLayer.isHidden = false }; if closeButton.isHidden { closeButton.isHidden = false }
        if fullButton.isHidden != !movable { fullButton.isHidden = !movable }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        if frameLayer.frame != bounds { frameLayer.frame = bounds }
        if let layer { shadowPathCache.update(layer: layer, active: true, rect: bounds, cornerRadius: 10) }
        if dim.frame != frameLayer.bounds { dim.frame = frameLayer.bounds }
        let done = card?.done ?? false, center = CGPoint(x: bounds.midX, y: bounds.midY)
        if dim.isHidden != !done { dim.isHidden = !done }; if badge.isHidden != !done { badge.isHidden = !done }
        if badge.position != center { badge.position = center }
        if let pointer = card?.pointer, !done {
            agentCursor.root.isHidden = false
            // AppKit layers grow up; the pointer's y is from the top. The cursor's root is scaled,
            // so its points are the frame's divided by the scale.
            let target = CGPoint(x: pointer.x * bounds.width / Self.cursorScale,
                                 y: (1 - pointer.y) * bounds.height / Self.cursorScale)
            let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            if animateCursor, cursorPositioned, !reduceMotion {
                agentCursor.glide(to: target, animated: true, speed: 1)
            } else {
                agentCursor.place(at: target)
            }
            cursorPositioned = true
            if clicked { agentCursor.ripple(animated: !reduceMotion, speed: 1) }
        } else {
            agentCursor.root.isHidden = true
            cursorPositioned = false
            agentCursor.place(at: agentCursor.tip ?? .zero)
        }
        CATransaction.commit()
        let closeFrame = CGRect(x: 6, y: bounds.height - 24, width: 18, height: 18), fullFrame = CGRect(x: max(28, bounds.width - 24), y: bounds.height - 24, width: 18, height: 18)
        if closeButton.frame != closeFrame { closeButton.frame = closeFrame }; if fullButton.frame != fullFrame { fullButton.frame = fullFrame }
        performWithTheme {
            frameLayer.borderColor = Palette.separator.cgColor
            closeButton.layer?.backgroundColor = Self.closeFill.cgColor
            fullButton.layer?.backgroundColor = Self.closeFill.cgColor
        }
    }

    /// Where the cursor's tip is drawn in the card's frame (tests).
    var cursorTip: CGPoint? {
        agentCursor.tip.map { CGPoint(x: $0.x * Self.cursorScale, y: $0.y * Self.cursorScale) }
    }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Which edge or corner `point` (in view bounds, y up) hits for manual resize.
    func resizeEdge(at point: CGPoint) -> ResizeEdge? {
        guard movable, !closeButton.frame.contains(point), !fullButton.frame.contains(point) else { return nil }
        let m = Self.resizeMargin
        let west = point.x <= m
        let east = point.x >= bounds.width - m
        let south = point.y <= m
        let north = point.y >= bounds.height - m
        switch (north, south, east, west) {
        case (true, false, false, true): return .nw
        case (true, false, true, false): return .ne
        case (false, true, false, true): return .sw
        case (false, true, true, false): return .se
        case (true, false, false, false): return .n
        case (false, true, false, false): return .s
        case (false, false, true, false): return .e
        case (false, false, false, true): return .w
        default: return nil
        }
    }

    /// Computes the resized frame for dragging `edge` by AppKit `delta` (y up), preserving `aspect`
    /// and anchoring the opposite edge inside ``area``.
    func resizedFrame(from start: CGRect, edge: ResizeEdge, delta: CGPoint) -> CGRect {
        let safeAspect = max(aspect, 0.01)
        let hasE = edge == .e || edge == .ne || edge == .se
        let hasW = edge == .w || edge == .nw || edge == .sw
        let hasN = edge == .n || edge == .nw || edge == .ne
        let hasS = edge == .s || edge == .sw || edge == .se
        let dw: CGFloat
        if (hasE || hasW) && (hasN || hasS) {
            let dwX = hasE ? delta.x : -delta.x
            let dwY = (hasN ? delta.y : -delta.y) / safeAspect
            dw = abs(dwX) >= abs(dwY) ? dwX : dwY
        } else if hasE {
            dw = delta.x
        } else if hasW {
            dw = -delta.x
        } else if hasN {
            dw = delta.y / safeAspect
        } else {
            dw = -delta.y / safeAspect
        }
        let width = min(maxWidthInArea, max(Self.minWidth, start.width + dw)).rounded()
        let height = (width * safeAspect).rounded()
        let x: CGFloat = if hasW { start.maxX - width } else if hasE { start.minX } else { start.midX - width / 2 }
        // AppKit grows up: dragging north pins minY (bottom); dragging south pins maxY (top).
        let y: CGFloat = if hasS { start.maxY - height } else if hasN { start.minY } else { start.maxY - height }
        let clampedX = min(max(area.minX, x), max(area.minX, area.maxX - width))
        let clampedY = min(max(area.minY, y), max(area.minY, area.maxY - height))
        return CGRect(x: clampedX, y: clampedY, width: width, height: height)
    }

    /// Dragging an edge or corner resizes the card; dragging the body moves it without resizing.
    /// When controls are off, a click still enlarges and shrinks the card.
    public override func mouseDown(with event: NSEvent) {
        guard card != nil, !gone else { return }
        guard movable, let window, superview != nil else { return toggleExpanded() }
        let start = event.locationInWindow
        let localStart = convert(start, from: nil)
        let startFrame = frame
        if let edge = resizeEdge(at: localStart) {
            var resized = false
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(timeIntervalSinceNow: 5),
                                              inMode: .eventTracking, dequeue: true) {
                let delta = CGPoint(x: next.locationInWindow.x - start.x, y: next.locationInWindow.y - start.y)
                if !resized, hypot(delta.x, delta.y) >= 1 { resized = true }
                if resized {
                    let nextFrame = resizedFrame(from: startFrame, edge: edge, delta: delta)
                    customWidth = nextFrame.width
                    frame = nextFrame
                    let to = fractions(of: nextFrame.origin, size: nextFrame.size)
                    move(Move(x: to.x, y: to.y), send: false)
                    layoutContents()
                }
                if next.type == .leftMouseUp { break }
            }
            if resized {
                updateFullLabel()
                let to = fractions(of: frame.origin, size: frame.size)
                move(Move(x: to.x, y: to.y))
            }
            return
        }
        let origin = frame.origin
        var dragged = false
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp], until: Date(timeIntervalSinceNow: 5),
                                          inMode: .eventTracking, dequeue: true) {
            let delta = CGPoint(x: next.locationInWindow.x - start.x, y: next.locationInWindow.y - start.y)
            if !dragged, hypot(delta.x, delta.y) >= Self.dragSlop { dragged = true }
            if dragged {
                let to = fractions(of: CGPoint(x: origin.x + delta.x, y: origin.y + delta.y), size: frame.size)
                move(Move(x: to.x, y: to.y), send: false)
                let next = self.origin(for: frame.size)
                if frame.origin != next { setFrameOrigin(next) }
            }
            if next.type == .leftMouseUp { break }
        }
        if dragged {
            let to = fractions(of: frame.origin, size: frame.size)
            move(Move(x: to.x, y: to.y))
        }
    }

    public override func mouseUp(with event: NSEvent) {}

    public override func accessibilityPerformPress() -> Bool {
        toggleExpanded()
        return true
    }

    /// The small card enlarges to a bounded floating card, and the enlarged (or manually enlarged)
    /// one shrinks back to resting size. Never takes over the whole pane.
    public func toggleExpanded() {
        guard card != nil else { return }
        let enlarged = expanded || (customWidth.map { $0 > Self.width + 8 } ?? false)
        customWidth = nil
        move(Move(size: enlarged ? .small : .large))
    }

    /// The expand button toggles between resting and enlarged floating size (never full-pane takeover).
    @objc public func toggleFull() {
        guard movable, card != nil else { return }
        toggleExpanded()
    }

    /// The person dismissed the card: it disappears completely with no Show Preview chip left behind.
    @objc private func close() {
        guard let session = card?.session else { return }
        endLinger()
        hiddenHere = true
        isHidden = true
        superview?.needsLayout = true
        onClose?(session)
    }

    private static func label(_ card: Card) -> String {
        let app = card.app.trimmingCharacters(in: .whitespaces)
        if card.done {
            return app.isEmpty
                ? String(localized: "terminal.computerUsePreview.doneNoApp", defaultValue: "App preview, done", bundle: .localizedModule)
                : String(localized: "terminal.computerUsePreview.done", defaultValue: "\(app), done", bundle: .localizedModule)
        }
        return app.isEmpty
            ? String(localized: "terminal.computerUsePreview.runningNoApp", defaultValue: "Live app preview", bundle: .localizedModule)
            : String(localized: "terminal.computerUsePreview.running", defaultValue: "\(app), live", bundle: .localizedModule)
    }

    /// The white check on the green disc (24 pt).
    private static let check: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 7, y: 12.5))
        path.addLine(to: CGPoint(x: 10.5, y: 9))
        path.addLine(to: CGPoint(x: 17, y: 15.5))
        return path
    }()
}
