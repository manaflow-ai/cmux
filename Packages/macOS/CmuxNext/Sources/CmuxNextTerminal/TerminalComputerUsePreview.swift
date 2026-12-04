public import AppKit
import CmuxAgentCursorKit
import CmuxNextDesign
import CmuxNextIcons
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
        /// The window's width in points: the cursor is drawn at the window's scale, as the chat's.
        public var windowWidth: Double?
        /// Where the daemon keeps the card; nil from a daemon that keeps none.
        public var place: Place?
        /// The person hid the card: it shows as the chip.
        public var hidden: Bool

        public init(session: String, app: String, done: Bool, frame: String, pointer: CGPoint? = nil, clicks: Int = 0,
                    windowWidth: Double? = nil, place: Place? = nil, hidden: Bool = false) {
            self.session = session
            self.app = app
            self.done = done
            self.frame = frame
            self.pointer = pointer
            self.clicks = clicks
            self.windowWidth = windowWidth
            self.place = place
            self.hidden = hidden
        }

        /// The card of a preview line's `card` object; nil for none or a malformed one.
        public init?(json: [String: Any]?) {
            guard let json, let session = json["session"] as? String, !session.isEmpty,
                  let frame = json["frame"] as? String, frame.hasPrefix("data:image/") else { return nil }
            var pointer: CGPoint?
            var clicks = 0
            var windowWidth: Double?
            if let p = json["pointer"] as? [String: Any], let x = (p["x"] as? NSNumber)?.doubleValue,
               let y = (p["y"] as? NSNumber)?.doubleValue, (0...1).contains(x), (0...1).contains(y) {
                pointer = CGPoint(x: x, y: y)
                clicks = (p["click"] as? NSNumber)?.intValue ?? 0
                windowWidth = (p["windowWidth"] as? NSNumber)?.doubleValue
            }
            var place: Place?
            if let p = json["place"] as? [String: Any], let x = (p["x"] as? NSNumber)?.doubleValue,
               let y = (p["y"] as? NSNumber)?.doubleValue {
                place = Place(x: x, y: y, size: (p["size"] as? String).flatMap(Size.init(rawValue:)) ?? .small)
            }
            self.init(session: session, app: json["app"] as? String ?? "", done: json["done"] as? Bool ?? false,
                      frame: frame, pointer: pointer, clicks: clicks, windowWidth: windowWidth, place: place,
                      hidden: json["hidden"] as? Bool ?? false)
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

    /// The close and expand buttons' fills, as the agent chat's card draws them
    /// (`--cu-preview-close-fill`, `-hover`, `-press`): a dark translucent circle readable over a
    /// light or a dark window.
    static let closeFill = NSColor.black.withAlphaComponent(0.52)
    static let closeHover = NSColor(white: 0.24, alpha: 0.66)
    static let closePress = NSColor.black.withAlphaComponent(0.64)

    /// The narrowest a manual resize makes the card (the chat's `COMPUTER_USE_PREVIEW_MIN_WIDTH`).
    public static let minWidth: CGFloat = 140
    /// The small card's width: a share of the pane's width within bounds (the chat's
    /// `COMPUTER_USE_PREVIEW_WIDTH`, `--cu-preview-small`); its height is at most
    /// ``smallHeightShare`` of the pane's.
    public static let smallWidth = (min: CGFloat(180), share: CGFloat(0.28), max: CGFloat(320))
    static let smallHeightShare: CGFloat = 0.4
    /// The enlarged card: up to this share of the pane's width and height (the chat's `data-expanded`).
    public static let expandedShare: CGFloat = 0.6
    /// The narrowest pane that shows the card (the chat's `COMPUTER_USE_PREVIEW_MIN_PANE`).
    public static let minPaneWidth: CGFloat = 600
    /// The small card's width in a pane `paneWidth` wide.
    public static func smallWidth(paneWidth: CGFloat) -> CGFloat {
        min(smallWidth.max, max(smallWidth.min, paneWidth * smallWidth.share)).rounded()
    }

    /// The agent's cursor box in the window's points (the chat's `CURSOR_POINTS`), the least it is
    /// drawn and its width without a known window width (`CURSOR_MIN_PX`, `CURSOR_FALLBACK_PX`).
    static let cursorPoints: CGFloat = 19
    static let cursorMinWidth: CGFloat = 8
    static let cursorFallbackWidth: CGFloat = 12

    /// The chat card's motion (`--agent-motion-in`, `-move`, `-out`): in, a fade over `in` and a
    /// rise and scale from ``enterScale`` over `move`; out, a fade and scale down over `out`.
    static let motionIn: CFTimeInterval = 0.12
    static let motionMove: CFTimeInterval = 0.18
    static let motionOut: CFTimeInterval = 0.08
    static let enterScale: CGFloat = 0.96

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
    /// The pending linger of a done card, with its session.
    private var linger: (session: String, task: Task<Void, Never>)?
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
            updateShown()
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
    /// The size of the pane the card sits in (the host sets it on layout). A pane narrower than
    /// ``minPaneWidth`` shows no card, as the chat's.
    var paneWidth: CGFloat = 800 {
        didSet {
            guard oldValue != paneWidth else { return }
            invalidateIntrinsicContentSize()
            updateShown()
        }
    }
    var paneHeight: CGFloat = 600 { didSet { if oldValue != paneHeight { invalidateIntrinsicContentSize() } } }
    /// Where the card may go in its host: the pane less its margins and the find bar (the host
    /// sets it on layout).
    var area: CGRect = CGRect(x: 12, y: 12, width: 776, height: 576) {
        didSet { if oldValue.size != area.size { invalidateIntrinsicContentSize() } }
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
    private let closeButton = PreviewChromeButton()
    private let fullButton = PreviewChromeButton()
    private var aspect: CGFloat = 0.625
    private var decoding: String?

    /// The cursor's scale in the card: the window's (``cursorPoints`` in the window's points is
    /// the card's share of its width), at least ``cursorMinWidth`` wide; without a window width,
    /// ``cursorFallbackWidth`` wide. The chat's `cursorStyle` (cursorArtModel.ts).
    var cursorScale: CGFloat {
        let width: CGFloat = if let window = card?.windowWidth, window > 0, bounds.width > 0 {
            max(Self.cursorMinWidth, Self.cursorPoints / CGFloat(window) * bounds.width)
        } else {
            Self.cursorFallbackWidth
        }
        return width / Self.cursorPointerWidth
    }
    /// The shared cursor's pointer width at scale 1.
    static var cursorPointerWidth: CGFloat { AgentCursorKite.pointerSize.width }

    public init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        // The chat card's window shadow: its two elevation steps (0 1 2 at 7%, 0 2 6 at 11%) as one.
        layer?.shadowOpacity = 0.16
        layer?.shadowRadius = 3
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        // The window alone, as the chat draws it: no edge and no corners of the card's own.
        frameLayer.masksToBounds = true
        frameLayer.contentsGravity = .resizeAspectFill
        // Done darkens the window (the chat's `brightness(0.45)`), never fades it.
        dim.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        dim.opacity = 0
        frameLayer.addSublayer(dim)
        agentCursor.root.isHidden = true
        frameLayer.addSublayer(agentCursor.root)
        // A 24 pt success disc with a 2 pt ring in the page's color outside it (the chat's check).
        badge.path = CGPath(ellipseIn: CGRect(x: 1, y: 1, width: 26, height: 26), transform: nil)
        badge.bounds = CGRect(x: 0, y: 0, width: 28, height: 28)
        badge.lineWidth = 2
        badge.isHidden = true
        checkmark.path = Self.check
        checkmark.frame = badge.bounds
        checkmark.fillColor = nil
        checkmark.lineWidth = 1.5
        checkmark.lineCap = .round
        checkmark.lineJoin = .round
        badge.addSublayer(checkmark)
        frameLayer.addSublayer(badge)
        layer?.addSublayer(frameLayer)
        closeButton.image = NSImage.icon(.actionClose, size: 12)
        closeButton.contentTintColor = .white
        closeButton.bezelStyle = .circular
        closeButton.isBordered = false
        closeButton.wantsLayer = true
        closeButton.layer?.cornerRadius = 10 // radius-allow: a 20 pt circle (bezelStyle .circular) floating over the window preview, not a toolbar button
        closeButton.target = self
        closeButton.action = #selector(close)
        // On the press, as the card's own click: live, the release of a click on the card went
        // elsewhere, so a button acting on its release never acted (the expand button did nothing).
        closeButton.sendAction(on: .leftMouseDown)
        closeButton.setAccessibilityLabel(String(localized: "terminal.computerUsePreview.close", defaultValue: "Hide Preview", bundle: .localizedModule))
        addSubview(closeButton)
        fullButton.image = NSImage.icon(.viewExpand, size: 12)
        fullButton.contentTintColor = .white
        fullButton.bezelStyle = .circular
        fullButton.isBordered = false
        fullButton.wantsLayer = true
        fullButton.layer?.cornerRadius = 10 // radius-allow: the 20 pt circle beside the close button, the same chrome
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
            layer?.removeAllAnimations()
            place = Place()
            customWidth = nil
            pending = nil
            hiddenHere = false
            settled = nil
            endLinger()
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
        if card.done, previous?.done != true { landDone() }
        updateShown()
    }

    /// Whether the card shows: a card with a decoded frame, not dismissed or lingered out, in a
    /// pane wide enough. It eases in when it comes; ``leave()`` plays its exit.
    private var shouldShow: Bool {
        card != nil && !gone && frameLayer.contents != nil && paneWidth >= Self.minPaneWidth
    }

    private func updateShown() {
        if shouldShow {
            layer?.removeAnimation(forKey: "cu-leave-opacity")
            layer?.removeAnimation(forKey: "cu-leave-transform")
            guard isHidden else { return }
            isHidden = false
            superview?.needsLayout = true
            enter()
        } else if !isHidden {
            isHidden = true
            superview?.needsLayout = true
        }
    }

    private var motion: Bool { !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    /// `scale` about the card's center, raised by `rise` points (AppKit grows up).
    private func scaledTransform(_ scale: CGFloat, rise: CGFloat = 0) -> CATransform3D {
        let size = bounds.size == .zero ? intrinsicContentSize : bounds.size
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        var t = CATransform3DMakeTranslation(center.x, center.y + rise, 0)
        t = CATransform3DScale(t, scale, scale, 1)
        return CATransform3DTranslate(t, -center.x, -center.y, 0)
    }

    /// The chat card's entry: a fade, a 4 pt rise and a scale from ``enterScale``.
    private func enter() {
        guard motion, let layer else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Self.motionIn
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        let rise = CABasicAnimation(keyPath: "transform")
        rise.fromValue = NSValue(caTransform3D: scaledTransform(Self.enterScale, rise: -4))
        rise.toValue = NSValue(caTransform3D: CATransform3DIdentity)
        rise.duration = Self.motionMove
        rise.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: "cu-enter-opacity")
        layer.add(rise, forKey: "cu-enter-transform")
    }

    /// The chat card's exit: a fade and scale down over ``motionOut``, then hidden; with motion
    /// off, hidden at once.
    private func leave() async {
        if motion, !isHidden, let layer {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            let shrink = CABasicAnimation(keyPath: "transform")
            shrink.fromValue = NSValue(caTransform3D: CATransform3DIdentity)
            shrink.toValue = NSValue(caTransform3D: scaledTransform(Self.enterScale))
            for animation in [fade, shrink] {
                animation.duration = Self.motionOut
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animation.fillMode = .forwards
                animation.isRemovedOnCompletion = false
            }
            layer.add(fade, forKey: "cu-leave-opacity")
            layer.add(shrink, forKey: "cu-leave-transform")
            try? await Task.sleep(for: .milliseconds(Int(Self.motionOut * 1000)))
        }
        // A card that came back during the exit stays (``updateShown()`` took the exit off).
        guard !shouldShow else { return }
        layer?.removeAnimation(forKey: "cu-leave-opacity")
        layer?.removeAnimation(forKey: "cu-leave-transform")
        isHidden = true
        superview?.needsLayout = true
    }

    /// Done: the window darkens and the check scales in, as the chat's (`data-done`).
    private func landDone() {
        guard motion else { return }
        let darken = CABasicAnimation(keyPath: "opacity")
        darken.fromValue = 0
        darken.toValue = 1
        darken.duration = Self.motionMove
        darken.timingFunction = CAMediaTimingFunction(name: .easeOut)
        dim.add(darken, forKey: "cu-done")
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = Self.motionIn
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.8
        grow.toValue = 1
        grow.duration = Self.motionMove
        // The chat's landing curve: fast to full size and never past it.
        grow.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1, 0.3, 1)
        badge.add(fade, forKey: "cu-done-opacity")
        badge.add(grow, forKey: "cu-done-scale")
    }

    /// Starts the linger of a done card, or ends it (and shows the session again) when it runs
    /// again: the agent chat's `followDone` (computerUsePreview.ts).
    private func followDone(_ card: Card) {
        guard card.done else {
            endLinger()
            if settled == card.session { settled = nil }
            return
        }
        guard linger?.session != card.session, settled != card.session else { return }
        endLinger()
        let session = card.session
        let duration = lingerDuration
        // task-owner: one done card's linger; a running card, another session or a hide ends it (`linger`).
        let task = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            await self?.lingerEnded(session)
        }
        linger = (session, task)
    }

    private func endLinger() {
        linger?.task.cancel()
        linger = nil
    }

    /// The done card of `session` stayed its linger: it fades and goes until the session runs again.
    private func lingerEnded(_ session: String) async {
        guard linger?.session == session, card?.session == session, card?.done == true else { return }
        linger = nil
        settled = session
        await leave()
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
        let enlarged = expanded || (customWidth.map { $0 > Self.smallWidth(paneWidth: paneWidth) + 8 } ?? false)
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
            if resized { self.invalidateIntrinsicContentSize() }
            self.updateShown()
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
        // The window fits a box, as the chat's image fits its max width and height: small, a share
        // of the pane's width and at most a share of its height; enlarged, a larger share of both.
        let box: CGSize = if expanded {
            CGSize(width: paneWidth * Self.expandedShare, height: min(paneHeight * Self.expandedShare, area.height))
        } else {
            CGSize(width: Self.smallWidth(paneWidth: paneWidth),
                   height: min(Self.smallWidth(paneWidth: paneWidth), paneHeight * Self.smallHeightShare))
        }
        let width = max(1, min(maxWidthInArea, box.width, box.height / max(aspect, 0.01)))
        return NSSize(width: width.rounded(), height: (width * aspect).rounded())
    }

    public override var fittingSize: NSSize { intrinsicContentSize }

    public override func layout() {
        super.layout()
        layoutContents()
        window?.invalidateCursorRects(for: self)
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
        frameLayer.isHidden = false
        closeButton.isHidden = false
        fullButton.isHidden = !movable
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frameLayer.frame = bounds
        layer?.shadowPath = CGPath(rect: bounds, transform: nil)
        dim.frame = frameLayer.bounds
        let done = card?.done ?? false
        dim.opacity = done ? 1 : 0
        badge.isHidden = !done
        let scale = cursorScale
        agentCursor.root.transform = CATransform3DMakeScale(scale, scale, 1)
        badge.position = CGPoint(x: bounds.midX, y: bounds.midY)
        if let pointer = card?.pointer, !done {
            agentCursor.root.isHidden = false
            // AppKit layers grow up; the pointer's y is from the top. The cursor's root is scaled,
            // so its points are the frame's divided by the scale.
            let target = CGPoint(x: pointer.x * bounds.width / scale, y: (1 - pointer.y) * bounds.height / scale)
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
        // The chat's buttons: 20 pt circles 8 pt in from the window's top corners.
        closeButton.frame = CGRect(x: 8, y: bounds.height - 28, width: 20, height: 20)
        fullButton.frame = CGRect(x: max(32, bounds.width - 28), y: bounds.height - 28, width: 20, height: 20)
        performWithTheme {
            // The check's ring and glyph are the page's opaque color, never a fixed white: a dark
            // theme's success green is light (the chat's `--acpmux-base`, `--agent-page-bg`).
            badge.fillColor = Palette.success.cgColor
            badge.strokeColor = Palette.pageBackground.cgColor
            checkmark.strokeColor = Palette.pageBackground.cgColor
            closeButton.paint()
            fullButton.paint()
        }
    }

    /// Where the cursor's tip is drawn in the card's frame (tests).
    var cursorTip: CGPoint? {
        agentCursor.tip.map { CGPoint(x: $0.x * cursorScale, y: $0.y * cursorScale) }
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
        let enlarged = expanded || (customWidth.map { $0 > Self.smallWidth(paneWidth: paneWidth) + 8 } ?? false)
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
        onClose?(session)
        // task-owner: the card's exit; a card shown again meanwhile stays (``leave()``).
        Task { [weak self] in await self?.leave() }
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

    /// The check on the disc: the chat's 12 pt check icon, centered in the 28 pt badge (y up).
    private static let check: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 10, y: 14))
        path.addLine(to: CGPoint(x: 12.5, y: 11.5))
        path.addLine(to: CGPoint(x: 18, y: 17))
        return path
    }()
}

/// The card's close and expand buttons: the chat's dark circles, lighter under the pointer and
/// darker while pressed (`--cu-preview-close-hover`, `-press`).
final class PreviewChromeButton: NSButton {
    private var hovering = false
    private var pressed = false
    private var hoverArea: NSTrackingArea?

    func paint() {
        let fill = pressed ? TerminalComputerUsePreview.closePress : hovering ? TerminalComputerUsePreview.closeHover
            : TerminalComputerUsePreview.closeFill
        layer?.backgroundColor = fill.cgColor
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        paint()
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        paint()
    }

    override func mouseDown(with event: NSEvent) {
        pressed = true
        paint()
        super.mouseDown(with: event)
        pressed = false
        paint()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
