public import CmuxAgentCursorKit
import Foundation
public import QuartzCore

/// One agent's cursor in a window: the shared agent cursor (``AgentCursorKite``, the one Computer
/// Use draws on the desktop) plus what only a window has: a dot at the tab chip or column edge
/// when the target is hidden, the name tag and chip kept inside the visible page, and the
/// paused tint while the person drives. All layers sit under ``root``, at the host layer's
/// origin, in its y-down coordinates. A wrapper, not a CALayer subclass, so CoreAnimation's
/// presentation copies never run app code.
public final class AgentCursorLayer {
    /// The shared cursor: pointer, name tag, chip and effects.
    public let kite: AgentCursorKite
    /// The cursor's layers, in the host layer's coordinates.
    public var root: CALayer { kite.root }
    /// The hidden target's dot, at its tab chip or column edge.
    let indicator = CAShapeLayer()
    /// How long the last glide played, 0 when it moved at once (Reduce Motion, animations off);
    /// nil before any glide (diagnostics and tests).
    public internal(set) var lastGlideDuration: CFTimeInterval?
    /// The cursor has a name tag to show.
    let hasName: Bool
    private let motion: AgentCursorMotionPolicy

    /// - Parameters:
    ///   - name: The name tag text; nil or empty shows no tag.
    ///   - scale: The pixel density to draw at.
    public init(name: String? = nil, scale: CGFloat = 2, motion: AgentCursorMotionPolicy = AgentCursorMotionPolicy()) {
        self.motion = motion
        kite = AgentCursorKite(yDown: true, scale: scale)
        hasName = !(name ?? "").isEmpty
        kite.label = name ?? ""
        indicator.path = CGPath(ellipseIn: CGRect(x: -5, y: -5, width: 10, height: 10), transform: nil)
        indicator.fillColor = AgentCursorKite.blue.cgColor
        indicator.strokeColor = CGColor(gray: 1, alpha: 1)
        indicator.lineWidth = 1.5
        indicator.contentsScale = scale
        indicator.isHidden = true
        kite.root.addSublayer(indicator)
    }

    /// Where the tip is (the model position; a glide ends there).
    public var tip: CGPoint { kite.body.position }

    /// The running animations of the cursor and its pointer (diagnostics: `debug.agent_cursor.demo`).
    public var animationKeys: [String] { (root.animationKeys() ?? []) + (kite.body.animationKeys() ?? []) }

    /// Where the tip is drawn now (mid-glide too).
    public var shownTip: CGPoint { (kite.body.presentation() ?? kite.body).position }

    /// The visible page the cursor is in, in host-layer coordinates; nil before the host knew it
    /// (the tag then rests below-right of the tip).
    var confinement: CGRect?
    private struct TagPlacementKey: Equatable {
        let tag: CGPoint?
        let chip: CGPoint?
        let tagSize: CGSize
        let chipSize: CGSize
    }

    /// Which side of the tip the tag is on now; kept between placements so an edge flips the tag
    /// once, not on every move (``AgentCursorTagLayout``).
    private(set) var tagLayout = AgentCursorTagLayout.resting
    private var appliedTagPlacement: TagPlacementKey?
    var onPlaceTag: (@MainActor () -> Void)?

    private static func pointsEqual(_ a: CGPoint, _ b: CGPoint) -> Bool {
        abs(a.x - b.x) < 0.001 && abs(a.y - b.y) < 0.001
    }

    private func isTagPlacementAligned(_ key: TagPlacementKey) -> Bool {
        let expectedTag = key.tag ?? AgentCursorKite.tagOffset
        guard Self.pointsEqual(kite.tagFrameFromTip.origin, expectedTag) else { return false }
        if let expectedChip = key.chip {
            guard let actualChip = kite.chipFrameFromTip, Self.pointsEqual(actualChip.origin, expectedChip) else { return false }
        }
        return true
    }

    /// Lays the name tag and chip out for the tip at `tip` (host-layer coordinates, where the
    /// cursor is or is about to be) so they stay inside ``confinement``.
    func layOutTag(tip: CGPoint) {
        let tag = kite.tagSize
        let chip = kite.chipSize
        let tagOffset: CGPoint?
        let chipOffset: CGPoint?
        if let bounds = confinement {
            // The side fits the tag and the chip stacked under (or over) it, so the chip never has
            // to be pushed back over the tag.
            let gap: CGFloat = hasName && chip != .zero ? AgentCursorTagLayout.captionGap : 0
            let block = CGSize(width: max(tag.width, chip.width), height: tag.height + gap + chip.height)
            tagLayout = tagLayout.next(size: block, tip: tip, bounds: bounds)
            let tagFrame = hasName ? tagLayout.frame(size: tag, tip: tip, bounds: bounds) : nil
            let chipFrame = chip == .zero ? nil : tagLayout.captionFrame(size: chip, tag: tagFrame, tip: tip, bounds: bounds)
            tagOffset = tagFrame.map { CGPoint(x: $0.minX - tip.x, y: $0.minY - tip.y) }
            chipOffset = chipFrame.map { CGPoint(x: $0.minX - tip.x, y: $0.minY - tip.y) }
        } else {
            tagLayout = .resting
            tagOffset = nil
            chipOffset = nil
        }
        let key = TagPlacementKey(tag: tagOffset, chip: chipOffset, tagSize: tag, chipSize: chip)
        if appliedTagPlacement == key, isTagPlacementAligned(key) { return }
        appliedTagPlacement = key
        kite.placeTag(tag: tagOffset, chip: chipOffset)
        onPlaceTag?()
    }

    /// The chip shows what the agent types now.
    var isCaptionShowing: Bool {
        if case .typing = kite.chip { return true }
        return false
    }

    /// Shows `text` in the chip with a caret, as Computer Use shows typing; it hides when typing
    /// stops.
    func showCaption(_ text: String, speed: Double?) {
        kite.showChip(.typing(text), animated: speed != nil, speed: speed ?? 1)
        layOutTag(tip: tip)
    }

    /// The name tag's text, nil without a tag (diagnostics: `debug.agent_cursor`).
    public var tagText: String? { hasName ? kite.label : nil }
    /// The chip's typed text (diagnostics).
    public var captionString: String? {
        if case .typing(let text) = kite.chip { return text }
        return nil
    }

    /// The name tag's frame from the tip, in host-layer coordinates (tests and diagnostics).
    public var tagFrame: CGRect { kite.tagFrameFromTip }
    /// The chip's frame from the tip, nil while it hides (tests and diagnostics).
    public var chipFrame: CGRect? { kite.chipFrameFromTip }
    /// The name tag shows.
    public var showsTag: Bool { !kite.nameTag.isHidden }
    /// The name tag's fill (it deepens while highlighted).
    public var tagFill: CGColor? { kite.nameTag.backgroundColor }

    /// The person paused or took over: the cursor takes Computer Use's paused amber and stays.
    public var isPaused = false {
        didSet { if isPaused != oldValue { kite.standingAlert = isPaused ? .paused : nil } }
    }

    /// The pointer is on the tag (it is a link to the agent's workspace): the tag deepens.
    public var isTagHighlighted: Bool {
        get { kite.isTagHighlighted }
        set { kite.isTagHighlighted = newValue }
    }

    /// The name tag's frame in host-layer coordinates where it is drawn now.
    var shownTagFrame: CGRect {
        let tip = shownTip
        return kite.tagFrameFromTip.offsetBy(dx: tip.x, dy: tip.y)
    }

    /// The target is hidden: a dot at its tab chip or column edge, no pointer.
    public var showsIndicator = false {
        didSet {
            guard showsIndicator != oldValue else { return }
            indicator.isHidden = !showsIndicator; kite.body.isHidden = showsIndicator
        }
    }

    /// Moves the hidden target's dot to `point`.
    func placeIndicator(at point: CGPoint) {
        if indicator.position != point { indicator.position = point }
    }

    /// Idle hide (agent-cursor.md): one opacity animation that begins `delay` seconds from now
    /// and holds the cursor hidden; every agent action arms it again, which shows the cursor at
    /// once. No timer.
    func armIdleHide(after delay: CFTimeInterval) {
        if let fade = motion.idleFade?(delay, root) { root.add(fade, forKey: Self.idleHideKey) }
    }

    public func markCompletedAndFadeOut() {
        armIdleHide(after: 0.72)
    }

    static let idleHideKey = "agentCursor.idleHide"
}
