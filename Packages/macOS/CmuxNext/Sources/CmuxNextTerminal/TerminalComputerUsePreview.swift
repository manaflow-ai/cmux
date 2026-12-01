public import AppKit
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
/// permanently for the session with nothing left in its place.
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
    /// Dismissed: completely hidden with no "Show Preview" chip left behind.
    private var gone: Bool { hiddenCard }
    /// The width of the pane the card sits in (the host sets it on layout).
    var paneWidth: CGFloat = 800 { didSet { if oldValue != paneWidth { invalidateIntrinsicContentSize() } } }
    /// Where the card may go in its host: the pane less its margins and the find bar (the host
    /// sets it on layout).
    var area: CGRect = CGRect(x: 12, y: 12, width: 776, height: 576) {
        didSet { if oldValue.size != area.size, expanded || customWidth != nil { invalidateIntrinsicContentSize() } }
    }

    private let frameLayer = CALayer()
    private let dim = CALayer()
    let ripple = CAShapeLayer()
    let cursor = CAGradientLayer()
    private let cursorMask = CAShapeLayer()
    private var cursorPositioned = false
    private let badge = CAShapeLayer()
    private let checkmark = CAShapeLayer()
    private let closeButton = NSButton()
    private let fullButton = NSButton()
    private var aspect: CGFloat = 0.625
    private var decoding: String?

    /// Duration of the cursor's glide between pointer updates, matching the worker (`--glide-ms 150`)
    /// and the agent chat preview (`computerUsePreview.css`).
    static let cursorGlideDuration: CFTimeInterval = 0.15
    private static let cursorBoxSize: CGFloat = 18
    private static let cursorTip = CGPoint(x: 2, y: 16)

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
        ripple.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 14, height: 14), transform: nil)
        ripple.bounds = CGRect(x: 0, y: 0, width: 14, height: 14)
        let rippleBlue = NSColor(srgbRed: 0x2D / 255, green: 0x8C / 255, blue: 0xFF / 255, alpha: 1) // colour-allow: the click ripple blue (#2D8CFF), matching computerUsePreview.css
        ripple.strokeColor = rippleBlue.withAlphaComponent(0.55).cgColor
        ripple.fillColor = rippleBlue.withAlphaComponent(0.18).cgColor
        ripple.lineWidth = 1
        ripple.opacity = 0
        frameLayer.addSublayer(ripple)
        cursor.bounds = CGRect(x: 0, y: 0, width: Self.cursorBoxSize, height: Self.cursorBoxSize)
        cursor.anchorPoint = CGPoint(x: Self.cursorTip.x / Self.cursorBoxSize, y: Self.cursorTip.y / Self.cursorBoxSize)
        cursor.startPoint = CGPoint(x: 0.1, y: 0.9)
        cursor.endPoint = CGPoint(x: 0.65, y: 0.15)
        cursor.colors = [
            NSColor(srgbRed: 0x62 / 255, green: 0xD8 / 255, blue: 0xFB / 255, alpha: 1).cgColor, // colour-allow: cmux NEXT Computer Use kite logo top gradient stop (#62D8FB)
            NSColor(srgbRed: 0x26 / 255, green: 0x91 / 255, blue: 0xFC / 255, alpha: 1).cgColor, // colour-allow: cmux NEXT Computer Use kite logo mid gradient stop (#2691FC)
            NSColor(srgbRed: 0x30 / 255, green: 0x60 / 255, blue: 0xF6 / 255, alpha: 1).cgColor, // colour-allow: cmux NEXT Computer Use kite logo bottom gradient stop (#3060F6)
        ]
        cursor.locations = [0, 0.45, 1]
        cursorMask.path = Self.kitePath
        cursorMask.frame = cursor.bounds
        cursor.mask = cursorMask
        cursor.isHidden = true
        frameLayer.addSublayer(cursor)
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
            cursorPositioned = false
            cursor.removeAllAnimations()
            ripple.removeAllAnimations()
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
            cursor.removeAllAnimations()
            ripple.removeAllAnimations()
        } else if let echoed = card.place {
            if let pending, !Self.echoes(echoed, pending) {
                // A frame sent before the daemon had the person's move: keep the move.
            } else {
                pending = nil
                place = echoed
            }
        }
        if hiddenHere, card.hidden { hiddenHere = false }
        setAccessibilityLabel(Self.label(card))
        if card.frame != previous?.frame { decode(card.frame) }
        if place.size != before.size { sizeChanged() } else if place != before { superview?.needsLayout = true }
        let clicked = sameSession && card.clicks > (previous?.clicks ?? 0)
        if previous?.done != card.done || previous?.pointer != card.pointer || clicked {
            layoutContents(animateCursor: sameSession && previous?.pointer != card.pointer, clicked: clicked)
        }
        if gone { isHidden = true } else if isHidden, frameLayer.contents != nil { isHidden = false }
    }

    /// Whether the daemon's `place` has every part of the person's `move`.
    static func echoes(_ place: Place, _ move: Move) -> Bool {
        (move.x.map { abs($0 - place.x) < 0.0005 } ?? true) && (move.y.map { abs($0 - place.y) < 0.0005 } ?? true)
            && (move.size.map { $0 == place.size } ?? true)
    }

    /// The person's change: drawn now, sent to the App, kept until a card echoes it.
    func move(_ change: Move) {
        guard let session = card?.session else { return }
        let before = place
        place = Place(x: change.x ?? place.x, y: change.y ?? place.y, size: change.size ?? place.size)
        pending = Move(x: change.x ?? pending?.x, y: change.y ?? pending?.y, size: change.size ?? pending?.size)
        if place.size != before.size { sizeChanged() } else { superview?.needsLayout = true }
        onMove?(session, change)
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
        return CGPoint(x: area.minX + CGFloat(place.x) * room.width, y: area.maxY - size.height - CGFloat(place.y) * room.height)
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
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: 10, cornerHeight: 10, transform: nil)
        dim.frame = frameLayer.bounds
        let done = card?.done ?? false
        dim.isHidden = !done
        badge.isHidden = !done
        badge.position = CGPoint(x: bounds.midX, y: bounds.midY)
        if let pointer = card?.pointer, !done {
            cursor.isHidden = false
            // Flipped: AppKit layers grow up; the pointer's y is from the top.
            // `cursor.anchorPoint` sits at the kite's tip, so `position` lands the tip directly on the target.
            let target = CGPoint(x: pointer.x * bounds.width, y: (1 - pointer.y) * bounds.height)
            let from = cursor.presentation()?.position ?? cursor.position
            // The cursor gate: Reduce Motion, `ui.animations.enabled`, `ui.animations.cursor` and speed "off" snap.
            let moves = Motion.cursor.animatesMovement(in: window)
            if animateCursor, cursorPositioned, moves, from != target {
                // motion: allow the worker's 150 ms glide, played only when Motion.cursor's gate animates movement
                let glide = CABasicAnimation(keyPath: "position")
                glide.fromValue = NSValue(point: from)
                glide.toValue = NSValue(point: target)
                glide.duration = Self.cursorGlideDuration
                glide.timingFunction = Motion.cursor.fadeCurve
                cursor.add(glide, forKey: "glide")
            } else if !animateCursor {
                cursor.removeAnimation(forKey: "glide")
            }
            cursor.position = target
            cursorPositioned = true
            if clicked, moves { playClickRipple(at: target, delayed: animateCursor && from != target) }
        } else {
            cursor.isHidden = true
            cursorPositioned = false
            cursor.removeAnimation(forKey: "glide")
            ripple.removeAnimation(forKey: "click")
        }
        CATransaction.commit()
        closeButton.frame = CGRect(x: 6, y: bounds.height - 24, width: 18, height: 18)
        fullButton.frame = CGRect(x: max(28, bounds.width - 24), y: bounds.height - 24, width: 18, height: 18)
        performWithTheme {
            frameLayer.borderColor = Palette.separator.cgColor
            closeButton.layer?.backgroundColor = Self.closeFill.cgColor
            fullButton.layer?.backgroundColor = Self.closeFill.cgColor
        }
    }

    private func playClickRipple(at point: CGPoint, delayed: Bool) {
        ripple.position = point
        ripple.removeAnimation(forKey: "click")
        // motion: allow the click ripple runs only when Motion.cursor's gate animates movement (the caller checks), for its clickPulse time
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = 0.9
        opacity.toValue = 0.0
        // motion: allow the ripple's grow, in the same gated group
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.4
        scale.toValue = 1.6
        // motion: allow one group so the fade and grow end together, timed by the clickPulse token
        let group = CAAnimationGroup()
        group.animations = [opacity, scale]
        group.duration = Motion.cursor.duration(.clickPulse)
        group.timingFunction = Motion.cursor.fadeCurve
        if delayed { group.beginTime = CACurrentMediaTime() + Self.cursorGlideDuration }
        group.fillMode = .backwards
        ripple.add(group, forKey: "click")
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
                setFrameOrigin(self.origin(for: frame.size, at: to))
            }
            if next.type == .leftMouseUp { break }
        }
        if dragged {
            let to = fractions(of: frame.origin, size: frame.size)
            move(Move(x: to.x, y: to.y))
        }
    }

    /// ``origin(for:)`` at the fractions `at` instead of the card's place.
    private func origin(for size: CGSize, at: (x: Double, y: Double)) -> CGPoint {
        let room = CGSize(width: max(0, area.width - size.width), height: max(0, area.height - size.height))
        return CGPoint(x: area.minX + CGFloat(at.x) * room.width, y: area.maxY - size.height - CGFloat(at.y) * room.height)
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

    /// cmux NEXT Computer Use's kite logo (`computerUseTile.png`, matching
    /// `cmux-computer-use/src/platform/macos/overlay.rs` and `AgentCursorOverlay.swift`),
    /// scaled for the preview card with its rounded tip landing on ``cursorTip``.
    private static let kitePath: CGPath = {
        let scale: CGFloat = 0.09
        let point = { (x: CGFloat, y: CGFloat) -> CGPoint in
            CGPoint(x: cursorTip.x + (x - 38.4) * scale, y: cursorTip.y - (y - 45.9) * scale)
        }
        let corners: [(x: CGFloat, y: CGFloat, radius: CGFloat)] = [
            (21.0, 28.0, 16.0), (168.0, 91.0, 8.0), (112.0, 124.0, 6.0), (84.5, 190.0, 15.0),
        ]
        let path = CGMutablePath()
        let first = corners[0], last = corners[corners.count - 1]
        path.move(to: point((last.x + first.x) / 2, (last.y + first.y) / 2))
        for i in corners.indices {
            let corner = corners[i]
            let next = corners[(i + 1) % corners.count]
            path.addArc(tangent1End: point(corner.x, corner.y),
                        tangent2End: point(next.x, next.y),
                        radius: corner.radius * scale)
        }
        path.closeSubpath()
        return path
    }()

    /// The white check on the green disc (24 pt).
    private static let check: CGPath = {
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 7, y: 12.5))
        path.addLine(to: CGPoint(x: 10.5, y: 9))
        path.addLine(to: CGPoint(x: 17, y: 15.5))
        return path
    }()
}
