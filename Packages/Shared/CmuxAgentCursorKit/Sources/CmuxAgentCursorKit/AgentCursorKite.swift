// SPDX-License-Identifier: GPL-3.0-or-later
public import AppKit
public import CmuxAgentCursor
public import QuartzCore

/// The agent cursor: cmux Computer Use's blue kite (its logo without the tile), the agent's name
/// in a blue pill, and a chip under it that names each step. Every agent surface draws this one
/// cursor: the Computer Use desktop overlay (cmux Remote, one panel per screen) and browser use
/// (the cmux app's window overlay). A host adds ``root`` to its own layer and tells it where the
/// tip goes; the cursor does the rest.
///
/// - ``root`` sits at the host layer's origin with zero size, so its coordinates are the host's.
///   Effects (ripples, trails, look brackets, scroll marks) go there and stay where they happened.
/// - ``body`` is the pointer, the name and the chip; its `position` is the tip. Inside it the
///   design is drawn y-up whatever the host's orientation (`yDown` flips the body's geometry), so
///   both hosts show the same pixels.
///
/// Motion: a glide is one keyframe animation on the render server along a critically damped,
/// straight plan (`GlideMotion.codexPlan`), with a fading comet trail behind it. Nothing runs
/// while the agent is idle: no display link, no timer but each effect's one-shot removal and the
/// chip's display time. `animated` false (Reduce Motion, animations off) applies every change at
/// once and draws no pulse; `speed` is the app's animation speed.
@MainActor
public final class AgentCursorKite {
    /// The chip under the agent's name.
    public enum Chip: Equatable, Sendable {
        case text(String)
        /// What the agent types, with a blinking caret.
        case typing(String)
        /// A key combo as key caps (⌘ ⇧ S).
        case keys([String])
        /// The agent waits for the person (amber) or an action was refused (red); the pointer takes
        /// the same color until the chip clears.
        case alert(String, Alert)

        /// How long the chip shows when nothing replaces it.
        public var hold: TimeInterval {
            switch self {
            case .typing: 2.4
            case .alert(_, .paused): 15
            case .alert(_, .refused): 2.4
            default: 1.6
            }
        }
    }

    public enum Alert: Equatable, Sendable {
        case paused
        case refused

        public var color: NSColor {
            switch self {
            case .paused: NSColor(srgbRed: 0xFF / 255, green: 0x9F / 255, blue: 0x0A / 255, alpha: 1)
            case .refused: NSColor(srgbRed: 0xFF / 255, green: 0x45 / 255, blue: 0x3A / 255, alpha: 1)
            }
        }

        public var textColor: NSColor { self == .paused ? NSColor(white: 0.1, alpha: 1) : .white }
    }

    /// #0A84FF: ripples, trails, indicators and brackets.
    public static let blue = NSColor(srgbRed: 0x0A / 255, green: 0x84 / 255, blue: 0xFF / 255, alpha: 1)
    /// The pointer's deeper tone.
    public static let deepBlue = NSColor(srgbRed: 0x00 / 255, green: 0x5E / 255, blue: 0xE0 / 255, alpha: 1)
    /// Kite brand gradient stops shared with the pointer itself (`#62D8FB -> #2691FC -> #3060F6`),
    /// balanced slightly richer on the tag so white text stays crisp on every backdrop.
    static let tagSurface = NSColor(srgbRed: 0x26 / 255, green: 0x91 / 255, blue: 0xFC / 255, alpha: 1) // colour-allow: approved agent cursor kite brand palette
    static let tagHighlightedSurface = NSColor(srgbRed: 0x20 / 255, green: 0x58 / 255, blue: 0xE2 / 255, alpha: 1) // colour-allow: approved agent cursor kite brand palette
    static let tagBorder = NSColor.white.withAlphaComponent(0.28) // colour-allow: approved agent cursor kite brand palette
    static let tagGradientColors: [CGColor] = [
        NSColor(srgbRed: 0x3A / 255, green: 0xC1 / 255, blue: 0xFA / 255, alpha: 1).cgColor, // colour-allow: approved agent cursor kite brand palette
        NSColor(srgbRed: 0x26 / 255, green: 0x91 / 255, blue: 0xFC / 255, alpha: 1).cgColor, // colour-allow: approved agent cursor kite brand palette
        NSColor(srgbRed: 0x30 / 255, green: 0x60 / 255, blue: 0xF6 / 255, alpha: 1).cgColor, // colour-allow: approved agent cursor kite brand palette
    ]
    static let tagHighlightedGradientColors: [CGColor] = [
        NSColor(srgbRed: 0x26 / 255, green: 0x9E / 255, blue: 0xF2 / 255, alpha: 1).cgColor, // colour-allow: approved agent cursor kite brand palette
        NSColor(srgbRed: 0x1E / 255, green: 0x76 / 255, blue: 0xEB / 255, alpha: 1).cgColor, // colour-allow: approved agent cursor kite brand palette
        NSColor(srgbRed: 0x24 / 255, green: 0x4D / 255, blue: 0xDA / 255, alpha: 1).cgColor, // colour-allow: approved agent cursor kite brand palette
    ]
    /// The figure's scale over its design grid (a pointer about 30 pt tall: bigger than the
    /// person's own, so it reads as the agent's).
    public static let k: CGFloat = 1.3
    public static let pointerSize = CGSize(width: 24 * k, height: 28 * k)
    /// The pointer's tip inside its bounds (y up).
    public static let tipPoint = CGPoint(x: 2.5 * k, y: 26 * k)
    /// The widest the agent's name gets (points).
    public static let maxNameWidth: CGFloat = 200
    /// The name tag's resting top-left corner from the tip, y down: below and right of the
    /// pointer, tucked close while staying clear of its body.
    public static let tagOffset = CGPoint(x: 24, y: 24)
    /// The gap between the name tag and the chip under it.
    public static let chipGap: CGFloat = 5
    public static var captionSize: CGFloat { NSFont.preferredFont(forTextStyle: .caption1).pointSize }

    /// The cursor's container, in the host layer's coordinates.
    public let root = CALayer()
    /// The pointer, name and chip; `position` is the tip.
    public let body = CALayer()
    /// The pointer, scaled and shaken around the tip.
    let figure = CALayer()
    let shadow = CAShapeLayer()
    /// The solid fill an alert paints the kite in.
    let pointer = CAShapeLayer()
    /// The kite's brand gradient, masked to its shape.
    let brandFill = CAGradientLayer()
    let brandMask = CAShapeLayer()
    public let nameTag = CALayer()
    let tagBrandFill = CAGradientLayer()
    let dot = CALayer()
    let name = CATextLayer()
    public let chipLayer = CALayer()
    private var chipContent: [CALayer] = []
    private var chipTimer: Timer?
    /// Effect layers (ripples, trails, marks) waiting for their display time to end, by id.
    private var effectsShown: [Int: [CALayer]] = [:]
    private var nextEffect = 0
    /// The tip in the host's coordinates, once placed.
    public private(set) var tip: CGPoint?
    /// When (media time) the running glide reaches ``tip``; now or earlier when none runs.
    private var arrival: CFTimeInterval = 0
    /// Seconds until the pointer is drawn at ``tip``: 0 unless a glide is on its way. Click
    /// feedback waits this long, so a ripple plays where and when the pointer lands.
    public var timeToArrival: CFTimeInterval { max(0, arrival - CACurrentMediaTime()) }
    /// The host layer's y axis points down (an `isFlipped` view's layer).
    public let yDown: Bool
    /// The pixel density every layer draws at.
    public var scale: CGFloat {
        didSet { if scale != oldValue { applyScale(to: root) } }
    }
    /// The chip that shows now, nil without one.
    public private(set) var chip: Chip?
    /// A host-set alert tint (browser use while the person drives), kept under a chip's own.
    public var standingAlert: Alert? {
        didSet { if standingAlert != oldValue { applyTint() } }
    }
    /// The pointer is on the name tag (a host may make it a link): the tag deepens.
    public var isTagHighlighted = false {
        didSet { if isTagHighlighted != oldValue { applyTint() } }
    }
    public var label = "" {
        didSet { if label != oldValue { layoutName() } }
    }
    /// The name tag's and chip's top-left corners from the tip, y down; nil keeps the resting
    /// layout (the tag at ``tagOffset``, the chip under it). Hosts that must keep them inside a
    /// region (a page) set them.
    public private(set) var tagOrigin: CGPoint?
    public private(set) var chipOrigin: CGPoint?

    /// - Parameters:
    ///   - yDown: The host layer's y axis points down.
    ///   - scale: The pixel density to draw at.
    public init(yDown: Bool, scale: CGFloat = 2) {
        self.yDown = yDown
        self.scale = scale
        let path = Self.pointerPath()
        root.anchorPoint = .zero
        root.bounds = .zero
        root.position = .zero
        root.masksToBounds = false
        body.anchorPoint = .zero
        body.bounds = .zero
        body.isGeometryFlipped = yDown
        figure.bounds = CGRect(origin: .zero, size: Self.pointerSize)
        figure.anchorPoint = CGPoint(x: Self.tipPoint.x / Self.pointerSize.width, y: Self.tipPoint.y / Self.pointerSize.height)
        figure.position = .zero
        for layer in [shadow, pointer] {
            layer.frame = figure.bounds
            layer.lineJoin = .round
            layer.path = path
        }
        shadow.fillColor = NSColor(srgbRed: 0x30 / 255, green: 0x60 / 255, blue: 0xF6 / 255, alpha: 1).cgColor
        shadow.shadowColor = NSColor(srgbRed: 0, green: 0.05, blue: 0.2, alpha: 1).cgColor
        shadow.shadowOpacity = 0.45
        shadow.shadowRadius = 1.5
        shadow.shadowOffset = CGSize(width: 0, height: -0.5)
        shadow.shadowPath = path
        pointer.fillColor = NSColor.clear.cgColor
        pointer.strokeColor = nil
        brandMask.path = path
        brandFill.frame = CGRect(origin: .zero, size: Self.pointerSize)
        brandFill.colors = [NSColor(srgbRed: 0x62 / 255, green: 0xD8 / 255, blue: 0xFB / 255, alpha: 1).cgColor,
                            NSColor(srgbRed: 0x26 / 255, green: 0x91 / 255, blue: 0xFC / 255, alpha: 1).cgColor,
                            NSColor(srgbRed: 0x30 / 255, green: 0x60 / 255, blue: 0xF6 / 255, alpha: 1).cgColor]
        brandFill.locations = [0, 0.45, 1]
        let gradStart = Self.kitePoint(x: 38.4, y: 45.9)
        let gradEnd = Self.kitePoint(x: 115.0, y: 145.0)
        brandFill.startPoint = CGPoint(x: gradStart.x / Self.pointerSize.width, y: gradStart.y / Self.pointerSize.height)
        brandFill.endPoint = CGPoint(x: gradEnd.x / Self.pointerSize.width, y: gradEnd.y / Self.pointerSize.height)
        brandFill.mask = brandMask
        pointer.addSublayer(brandFill)

        nameTag.borderColor = Self.tagBorder.cgColor
        nameTag.borderWidth = 0.75
        nameTag.shadowColor = NSColor(srgbRed: 0, green: 0.06, blue: 0.24, alpha: 1).cgColor // colour-allow: approved agent cursor kite brand palette
        nameTag.shadowOpacity = 0.36
        nameTag.shadowRadius = 6
        nameTag.shadowOffset = CGSize(width: 0, height: -1.5)
        nameTag.anchorPoint = .zero
        nameTag.isHidden = true
        tagBrandFill.colors = Self.tagGradientColors
        tagBrandFill.locations = [0, 0.48, 1]
        tagBrandFill.startPoint = CGPoint(x: 0, y: 1)
        tagBrandFill.endPoint = CGPoint(x: 1, y: 0)
        tagBrandFill.masksToBounds = true
        dot.isHidden = true
        Self.style(name, size: Self.captionSize, weight: .semibold, color: .white)
        nameTag.addSublayer(tagBrandFill)
        nameTag.addSublayer(name)

        chipLayer.borderColor = NSColor.white.withAlphaComponent(0.14).cgColor
        chipLayer.borderWidth = 1
        chipLayer.anchorPoint = .zero
        chipLayer.isHidden = true
        chipLayer.shadowColor = NSColor.black.cgColor
        chipLayer.shadowOpacity = 0.22
        chipLayer.shadowRadius = 4
        chipLayer.shadowOffset = CGSize(width: 0, height: -1)

        figure.addSublayer(shadow)
        figure.addSublayer(pointer)
        body.addSublayer(figure)
        body.addSublayer(nameTag)
        body.addSublayer(chipLayer)
        root.addSublayer(body)
        applyTint()
        applyScale(to: root)
    }

    // MARK: Shape

    /// A point of the logo's 192-pixel grid (y down) in `pointerSize` (y up).
    public static func kitePoint(x: CGFloat, y: CGFloat) -> CGPoint {
        let scale: CGFloat = 0.15
        return CGPoint(x: tipPoint.x + (x - 38.4) * scale, y: tipPoint.y - (y - 45.9) * scale)
    }

    /// The pointer: the cmux Computer Use logo's rounded kite without its tile. Its rounded tip
    /// lands on `tipPoint`. (`cmux-computer-use`'s Rust overlays draw the same kite on hosts
    /// without this package.)
    public static func pointerPath() -> CGPath {
        let scale: CGFloat = 0.15
        let corners: [(x: CGFloat, y: CGFloat, radius: CGFloat)] = [
            (21.0, 28.0, 16.0), (168.0, 91.0, 8.0), (112.0, 124.0, 6.0), (84.5, 190.0, 15.0),
        ]
        let path = CGMutablePath()
        let first = corners[0], last = corners[corners.count - 1]
        path.move(to: kitePoint(x: (last.x + first.x) / 2, y: (last.y + first.y) / 2))
        for i in corners.indices {
            let corner = corners[i]
            let next = corners[(i + 1) % corners.count]
            path.addArc(tangent1End: kitePoint(x: corner.x, y: corner.y),
                        tangent2End: kitePoint(x: next.x, y: next.y),
                        radius: corner.radius * scale)
        }
        path.closeSubpath()
        return path
    }

    // MARK: Placement and motion

    /// Puts the tip at `point` (host coordinates) at once, ending any glide.
    public func place(at point: CGPoint) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body.removeAnimation(forKey: "glide")
        body.removeAnimation(forKey: "drag")
        body.removeAnimation(forKey: "fade")
        body.position = point
        body.opacity = 1
        CATransaction.commit()
        tip = point
        arrival = 0
    }

    /// Glides the tip to `point` (host coordinates) from where it is: the straight, critically
    /// damped Computer Use motion with a comet trail. Unplaced, or with `animated` false, it moves
    /// at once. Already there or on its way there, a running glide plays on. Returns the seconds
    /// until the pointer arrives (0 when it jumped).
    @discardableResult
    public func glide(to point: CGPoint, animated: Bool, speed: Double) -> CFTimeInterval {
        guard let from = tip, animated else {
            place(at: point)
            return 0
        }
        guard hypot(from.x - point.x, from.y - point.y) >= 1 else { return timeToArrival }
        let start = (body.presentation() ?? body).position
        let plan = GlideMotion().codexPlan(fromX: start.x, fromY: start.y, toX: point.x, toY: point.y, endHeading: 0)
        return play(plan, from: start, animated: true, speed: speed)
    }

    /// Plays `plan` (host coordinates; its samples end at the new tip) from `start`. A host with
    /// its own plan (a traced human path) uses this; ``glide(to:animated:speed:)`` makes one.
    /// `trail` false draws no comet (a streamed human path: one short segment per sample).
    /// Returns the seconds it plays.
    @discardableResult
    public func play(_ plan: GlidePlan, from start: CGPoint, animated: Bool, speed: Double,
                     trail: Bool = true) -> CFTimeInterval {
        guard let last = plan.samples.last else { return 0 }
        let end = CGPoint(x: last.x, y: last.y)
        place(at: end)
        guard animated, plan.duration > 0 else { return 0 }
        // motion: allow the host's gate: `animated` is its animation switches and Reduce Motion, `speed` its animation speed.
        let move = plan.positionAnimation(from: start)
        move.duration = plan.duration / max(speed, 0.25)
        body.add(move, forKey: "glide")
        arrival = CACurrentMediaTime() + move.duration
        if trail {
            comet(along: [start] + plan.samples.map { CGPoint(x: $0.x, y: $0.y) }, duration: move.duration, speed: speed)
        }
        return move.duration
    }

    /// Fades the cursor out (or hides it at once) and calls `done` when it is gone.
    public func fadeOut(animated: Bool, speed: Double, done: @escaping @MainActor () -> Void) {
        chipTimer?.invalidate()
        chipTimer = nil
        guard animated else {
            done()
            return
        }
        // motion: allow gated by `animated` (the host's switches, Reduce Motion), speed from the app's animation speed.
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        // An exit runs faster than the glides it ends (about 0.2 s): the person has moved on.
        fade.duration = 0.18 / max(speed, 0.25)
        fade.isRemovedOnCompletion = false
        fade.fillMode = .forwards
        body.add(fade, forKey: "fade")
        Timer.scheduledTimer(withTimeInterval: fade.duration, repeats: false) { _ in
            MainActor.assumeIsolated { done() } // main-proof: a Timer scheduled from the main actor fires on the main run loop
        }
    }

    /// Ends the chip's display time (the host removes the cursor).
    public func invalidate() {
        chipTimer?.invalidate()
        chipTimer = nil
    }

    // MARK: Name and chip

    /// Shows `content` in the chip under the name for its ``Chip/hold`` (`pinned`: until replaced
    /// or cleared); typing shows a blinking caret.
    public func showChip(_ content: Chip, pinned: Bool = false, animated: Bool = false, speed: Double = 1) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chipContent.forEach { $0.removeFromSuperlayer() }
        chipContent = []
        chip = content
        let padX: CGFloat = 8, padY: CGFloat = 4, gap: CGFloat = 4
        var x = padX
        var height: CGFloat = 0
        switch content {
        case .alert(let text, let kind):
            let label = CATextLayer()
            Self.style(label, size: Self.captionSize, weight: .semibold, color: kind.textColor)
            label.string = text
            let size = Self.size(of: text, size: Self.captionSize, weight: .semibold)
            label.frame = CGRect(x: x, y: padY, width: size.width, height: size.height)
            chipLayer.addSublayer(label)
            chipContent.append(label)
            x += size.width
            height = size.height
        case .text(let text), .typing(let text):
            let label = CATextLayer()
            Self.style(label, size: Self.captionSize, weight: .medium, color: .white)
            label.string = text
            let size = Self.size(of: text, size: Self.captionSize, weight: .medium)
            label.frame = CGRect(x: x, y: padY, width: size.width, height: size.height)
            chipLayer.addSublayer(label)
            chipContent.append(label)
            x += size.width
            height = size.height
            if case .typing = content {
                let caret = CALayer()
                caret.backgroundColor = Self.blue.cgColor
                caret.frame = CGRect(x: x + 2, y: padY + 1, width: 2, height: size.height - 2)
                caret.cornerRadius = 1
                chipLayer.addSublayer(caret)
                chipContent.append(caret)
                x += 4
                if animated {
                    // motion: allow gated by `animated` (the host's switches, Reduce Motion), speed from the app's animation speed.
                    let blink = CABasicAnimation(keyPath: "opacity")
                    blink.fromValue = 1
                    blink.toValue = 0.15
                    blink.autoreverses = true
                    blink.repeatCount = 4
                    blink.duration = 0.4 / max(speed, 0.25)
                    caret.add(blink, forKey: "blink")
                }
            }
        case .keys(let caps):
            for cap in caps {
                let key = CALayer()
                key.backgroundColor = NSColor(white: 0.96, alpha: 1).cgColor
                key.cornerRadius = 4
                key.borderColor = NSColor(white: 0.7, alpha: 1).cgColor
                key.borderWidth = 0.5
                key.shadowColor = NSColor.black.cgColor
                key.shadowOpacity = 0.35
                key.shadowRadius = 0
                key.shadowOffset = CGSize(width: 0, height: -1)
                let text = CATextLayer()
                Self.style(text, size: Self.captionSize, weight: .semibold, color: NSColor(white: 0.12, alpha: 1))
                text.alignmentMode = .center
                text.string = cap
                let size = Self.size(of: cap, size: Self.captionSize, weight: .semibold)
                let width = max(size.width + 10, size.height + 6)
                key.frame = CGRect(x: x, y: padY, width: width, height: size.height + 4)
                text.frame = CGRect(x: 0, y: 2, width: width, height: size.height)
                key.addSublayer(text)
                chipLayer.addSublayer(key)
                chipContent.append(key)
                x += width + gap
                height = max(height, size.height + 4)
            }
            x -= gap
        }
        let chipSize = CGSize(width: x + padX, height: height + padY * 2)
        chipLayer.bounds = CGRect(origin: .zero, size: chipSize)
        chipLayer.cornerRadius = chipSize.height / 2
        chipLayer.isHidden = false
        chipLayer.opacity = 1
        applyTint()
        applyScale(to: chipLayer)
        layoutName()
        CATransaction.commit()
        chipTimer?.invalidate()
        chipTimer = nil
        // The chip's bounded display time: a one-shot hide, replaced by the next step.
        if !pinned {
            chipTimer = Timer.scheduledTimer(withTimeInterval: content.hold, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.clearChip() } // main-proof: scheduled from the main actor, fires on the main run loop
            }
        }
    }

    /// The chip hides and the cursor takes cmux blue again (or the host's standing alert).
    public func clearChip() {
        chipTimer?.invalidate()
        chipTimer = nil
        chip = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        chipLayer.isHidden = true
        applyTint()
        CATransaction.commit()
    }

    /// The chip's size, zero while it hides.
    public var chipSize: CGSize { chipLayer.isHidden ? .zero : chipLayer.bounds.size }
    /// The name tag's size, zero without a name.
    public var tagSize: CGSize { nameTag.isHidden ? .zero : nameTag.bounds.size }

    /// Places the name tag and the chip: their top-left corners from the tip, y down (nil: the
    /// resting layout). Moves at once.
    public func placeTag(tag: CGPoint?, chip: CGPoint?) {
        tagOrigin = tag
        chipOrigin = chip
        layoutName()
    }

    /// The name tag's frame in the host's coordinates, relative to the tip.
    public var tagFrameFromTip: CGRect {
        let size = nameTag.bounds.size
        let origin = tagOrigin ?? Self.tagOffset
        return CGRect(origin: yDown ? origin : CGPoint(x: origin.x, y: -origin.y - size.height), size: size)
    }

    /// The chip's frame in the host's coordinates, relative to the tip; nil while it hides.
    public var chipFrameFromTip: CGRect? {
        guard !chipLayer.isHidden else { return nil }
        let size = chipLayer.bounds.size
        let p = chipLayer.position // bottom-left, body space (y up)
        return CGRect(x: p.x, y: yDown ? -p.y - size.height : p.y, width: size.width, height: size.height)
    }

    private func applyTint() {
        let alert: Alert? = if case .alert(_, let kind) = chip { kind } else { standingAlert }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Alerts (amber, red) fill the kite solid; else the brand gradient.
        pointer.fillColor = (alert?.color ?? .clear).cgColor
        brandFill.isHidden = alert != nil
        chipLayer.backgroundColor = alert?.color.cgColor ?? NSColor(white: 0.08, alpha: 0.86).cgColor
        let tag = alert?.color ?? (isTagHighlighted ? Self.tagHighlightedSurface : Self.tagSurface)
        nameTag.backgroundColor = tag.cgColor
        tagBrandFill.isHidden = alert != nil
        tagBrandFill.colors = isTagHighlighted ? Self.tagHighlightedGradientColors : Self.tagGradientColors
        nameTag.borderColor = alert != nil
            ? NSColor.white.withAlphaComponent(0.35).cgColor
            : Self.tagBorder.cgColor
        name.foregroundColor = (alert?.textColor ?? .white).cgColor
        CATransaction.commit()
    }

    /// The name tag right of and below the tip, the chip under it (or where the host put them).
    private func layoutName() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        name.string = label
        nameTag.isHidden = label.isEmpty
        var size = Self.size(of: label, size: Self.captionSize, weight: .semibold)
        // A long name ends in an ellipsis instead of running off the screen.
        size.width = min(size.width, Self.maxNameWidth)
        let padX: CGFloat = 9, padY: CGFloat = 3.5
        let tagSize = CGSize(width: size.width + padX * 2, height: size.height + padY * 2)
        nameTag.bounds = CGRect(origin: .zero, size: tagSize)
        nameTag.cornerRadius = tagSize.height / 2
        tagBrandFill.frame = nameTag.bounds
        tagBrandFill.cornerRadius = tagSize.height / 2
        name.frame = CGRect(x: padX, y: padY, width: size.width, height: size.height)
        // Inside the body the design is y up: a top-left corner `o` from the tip (y down) is the
        // bottom-left corner (x, -o.y - height).
        let tag = tagOrigin ?? Self.tagOffset
        nameTag.position = CGPoint(x: tag.x, y: -tag.y - tagSize.height)
        let chipHeight = chipLayer.bounds.height
        let chipCorner = chipOrigin ?? CGPoint(x: tag.x, y: tag.y + (nameTag.isHidden ? 0 : tagSize.height + Self.chipGap))
        chipLayer.position = CGPoint(x: chipCorner.x, y: -chipCorner.y - chipHeight)
        applyScale(to: nameTag)
        CATransaction.commit()
    }

    // MARK: Drawing helpers

    static func style(_ text: CATextLayer, size: CGFloat, weight: NSFont.Weight, color: NSColor) {
        text.font = NSFont.systemFont(ofSize: size, weight: weight)
        text.fontSize = size
        text.foregroundColor = color.cgColor
        text.alignmentMode = .left
        text.anchorPoint = .zero
        text.truncationMode = .end
    }

    static func size(of text: String, size: CGFloat, weight: NSFont.Weight) -> CGSize {
        let font = NSFont.systemFont(ofSize: size, weight: weight)
        let measured = (text as NSString).size(withAttributes: [.font: font])
        return CGSize(width: ceil(measured.width), height: ceil(measured.height))
    }

    /// Every layer under `layer` draws at `scale` (vector paths, text, shadows stay sharp).
    func applyScale(to layer: CALayer) {
        layer.contentsScale = scale
        layer.rasterizationScale = scale
        layer.mask.map(applyScale(to:))
        for sub in layer.sublayers ?? [] { applyScale(to: sub) }
    }

    /// A new effect layer at the cursor's density, in ``root`` below the body.
    func effect<T: CALayer>(_ layer: T) -> T {
        applyScale(to: layer)
        root.insertSublayer(layer, below: body)
        return layer
    }

    /// Removes effect layers after their bounded display time (a one-shot, not a synchronization).
    func remove(_ layers: [CALayer], after seconds: TimeInterval) {
        nextEffect += 1
        let id = nextEffect
        effectsShown[id] = layers
        // The timer holds only the id; the layers stay with the cursor until it fires.
        Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.dropEffect(id) } // main-proof: scheduled from the main actor, fires on the main run loop
        }
    }

    /// The tip moves to `point` without ending a running glide (a drag's own move follows it).
    func moveTip(to point: CGPoint) { tip = point }

    /// The pointer lands at ``tip`` at media time `time`.
    func landAt(_ time: CFTimeInterval) { arrival = time }

    /// Removes every effect layer now (a ripple or trail of a session the host no longer shows).
    public func clearEffects() {
        for layers in effectsShown.values { layers.forEach { $0.removeFromSuperlayer() } }
        effectsShown.removeAll()
    }

    private func dropEffect(_ id: Int) {
        effectsShown.removeValue(forKey: id)?.forEach { $0.removeFromSuperlayer() }
    }

    static func fadeOut(_ layers: [CALayer], after delay: TimeInterval, duration: TimeInterval) {
        for layer in layers {
            // motion: allow called only from gated, animated effects.
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 1
            fade.toValue = 0
            fade.beginTime = CACurrentMediaTime() + delay
            fade.duration = duration
            fade.fillMode = .both
            fade.isRemovedOnCompletion = false
            layer.add(fade, forKey: "fadeOut")
        }
    }
}
