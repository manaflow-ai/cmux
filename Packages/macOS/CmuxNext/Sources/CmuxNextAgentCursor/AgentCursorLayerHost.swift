import CmuxAgentCursor
import CmuxAgentCursorKit
public import QuartzCore

/// Draws agent cursors inside one host layer: the window's `OverlayPlane` layer (y-down,
/// layout-root coordinates, kept above Chromium pages by `WindowOverlayLayer`). Each cursor is the
/// shared agent cursor (`AgentCursorKite`), so browser use and Computer Use look and move the
/// same. Travel is one keyframe animation per action on the render server, with no per-frame
/// work; the kite's one-shot timers end its chips and effects, and nothing runs while no agent acts.
public final class AgentCursorLayerHost: AgentCursorLayerHosting {
    /// The name tag text per session (``AgentCursorSessionLabel``); nil or
    /// empty shows no tag.
    public typealias Labeling = (String) -> String?

    /// How long a cursor stays after its agent's last action, so in-app and
    /// screen cursors leave together.
    public static let idleHideDelay: CFTimeInterval = 10

    private let hostLayer: CALayer
    private let label: Labeling
    private let motion: AgentCursorMotionPolicy
    private var cursors: [String: AgentCursorLayer] = [:]
    private var highlightedSession: String?
    private var highlightApplied = false
    var onHighlightScan: (@MainActor () -> Void)?
    /// A cursor came, went, showed or hid: the window's tag links may have
    /// changed (`WindowOverlayHost.agentCursorTagsDidChange`).
    public var onTagsChange: (() -> Void)?

    public init(hostLayer: CALayer, label: @escaping Labeling = { AgentCursorSessionLabel(sessionID: $0).text },
                motion: AgentCursorMotionPolicy = AgentCursorMotionPolicy()) {
        self.hostLayer = hostLayer
        self.label = label
        self.motion = motion
    }

    /// Sessions with a cursor layer, sorted (diagnostics).
    public var sessions: [String] {
        cursors.keys.sorted()
    }

    /// The cursor layer of a session (tests and diagnostics).
    public func cursorLayer(for session: String) -> AgentCursorLayer? {
        cursors[session]
    }

    /// The speed the cursor animates at now, nil when movement does not animate (Reduce Motion,
    /// animations off, a live resize).
    private var speed: Double? {
        motion.cursorSpeed(hostLayer)
    }

    public func apply(_ command: AgentCursorCommand) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        switch command {
        case let .place(session, point):
            let cursor = cursor(for: session)
            show(cursor, indicates: false)
            cursor.kite.place(at: point)
            cursor.layOutTag(tip: point)
            cursor.armIdleHide(after: Self.idleHideDelay)
        case let .glide(session, plan):
            let cursor = cursor(for: session)
            show(cursor, indicates: false)
            guard let last = plan.samples.last else { return }
            let end = CGPoint(x: last.x, y: last.y)
            // The tag rides with the pointer, laid out for where the glide ends.
            let realTime = plan.duration <= AgentCursorOverlayModel.maxFollowSeconds
            let speed = motion.glideSpeed(plan.duration, realTime, hostLayer)
            let played = cursor.kite.play(plan, from: cursor.shownTip, animated: speed != nil, speed: speed ?? 1,
                                          trail: false)
            cursor.lastGlideDuration = played
            cursor.layOutTag(tip: end)
            cursor.armIdleHide(after: played + Self.idleHideDelay)
        case let .confine(session, bounds):
            let target = cursor(for: session)
            if target.confinement != bounds { target.confinement = bounds }
        case let .touch(session):
            // The model touches only a cursor it placed; the tip stays where it is (mid-glide too).
            guard let cursor = cursors[session] else { return }
            show(cursor, indicates: false)
            cursor.layOutTag(tip: cursor.tip)
            cursor.armIdleHide(after: Self.idleHideDelay)
        case let .pulse(session):
            // A pulse follows its action's place or glide, which armed the idle hide.
            let speed = self.speed
            cursor(for: session).kite.ripple(animated: speed != nil, speed: speed ?? 1)
        case let .caption(session, text):
            // Only a placed cursor shows a caption (the model checks it);
            // typing keeps the cursor up as any input does.
            guard let cursor = cursors[session] else { return }
            cursor.showCaption(text, speed: speed)
            cursor.armIdleHide(after: Self.idleHideDelay)
        case let .indicate(session, anchor):
            let cursor = cursor(for: session)
            cursor.kite.place(at: anchor)
            cursor.placeIndicator(at: anchor)
            show(cursor, indicates: true)
            cursor.armIdleHide(after: Self.idleHideDelay)
        case let .reposition(session, point, indicates):
            let cursor = cursor(for: session)
            cursor.kite.place(at: point)
            cursor.placeIndicator(at: point)
            if !indicates { cursor.layOutTag(tip: point) }
            show(cursor, indicates: indicates)
            // The wait from the agent's last action goes on; only a cursor with none arms one.
            if cursor.root.animation(forKey: AgentCursorLayer.idleHideKey) == nil {
                cursor.armIdleHide(after: Self.idleHideDelay)
            }
        case let .hide(session):
            guard let cursor = cursors[session], !cursor.root.isHidden else { return }
            cursor.root.isHidden = true
        case let .setPaused(session, paused):
            // Never create a cursor for a pause: lease frames reach every
            // content, and the model refuses input while paused anyway.
            if let cursor = cursors[session], cursor.isPaused != paused { cursor.isPaused = paused }
        case let .remove(session):
            guard let cursor = cursors.removeValue(forKey: session) else { return }
            highlightApplied = false
            cursor.kite.invalidate()
            cursor.root.removeFromSuperlayer()
        }
        switch command {
        case .place, .glide, .touch, .indicate, .reposition, .hide, .remove: onTagsChange?()
        case .pulse, .caption, .setPaused, .confine: break
        }
    }

    private func show(_ cursor: AgentCursorLayer, indicates: Bool) {
        if cursor.root.isHidden { cursor.root.isHidden = false }
        if cursor.showsIndicator != indicates { cursor.showsIndicator = indicates }
    }

    /// The name tags a person can click now, by session, in the host
    /// layer's coordinates: shown cursors with a tag, not faded out after
    /// their agent went idle. A gliding tag is where it is drawn now.
    public func tagSpots() -> [AgentCursorTagSpot] {
        cursors.keys.sorted().compactMap { session in
            guard let cursor = cursors[session], cursor.hasName, !cursor.root.isHidden, !cursor.showsIndicator else { return nil }
            if cursor.root.animation(forKey: AgentCursorLayer.idleHideKey) != nil, let shown = cursor.root.presentation(),
               shown.opacity < 0.05 {
                return nil
            }
            return AgentCursorTagSpot(session: session, frame: cursor.shownTagFrame)
        }
    }

    /// Highlights the tag of `session` (the pointer is on it); nil highlights none.
    public func highlightTag(of session: String?) {
        guard !highlightApplied || highlightedSession != session else { return }
        highlightApplied = true
        highlightedSession = session
        for (key, cursor) in cursors {
            let next = key == session
            if cursor.isTagHighlighted != next { cursor.isTagHighlighted = next }
        }
        onHighlightScan?()
    }

    private func cursor(for session: String) -> AgentCursorLayer {
        if let existing = cursors[session] {
            return existing
        }
        let cursor = AgentCursorLayer(name: label(session), scale: max(hostLayer.contentsScale, 2), motion: motion)
        hostLayer.addSublayer(cursor.root)
        cursors[session] = cursor
        highlightApplied = false
        return cursor
    }
}
