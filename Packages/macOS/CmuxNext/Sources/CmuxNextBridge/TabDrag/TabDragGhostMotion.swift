@_implementationOnly import CCmuxLayoutReducerFFI
public import CmuxNextDesign
public import CoreGraphics

/// Motion model of the drag ghost. The ghost tracks the pointer with zero
/// lag, and every discontinuous change (card -> inline tab, a new strip
/// slot, spring back, drop) animates: the presented rect is the target plus
/// an offset that springs to zero, so a jump never teleports the ghost and
/// pointer motion is never smoothed away. The rules are Rust
/// (cmux-layout-reducer `tab_drag_ghost::GhostMotion`, `cmux_tab_drag_ghost_motion_*`).
public nonisolated struct TabDragGhostMotion: Sendable, Equatable {
    /// The tab image's screen rect the ghost is heading to.
    public private(set) var targetRect: CGRect
    private var dx = SpringValue(0)
    private var dy = SpringValue(0)
    private var dw = SpringValue(0)
    private var dh = SpringValue(0)
    /// 0 = inline tab, 1 = floating preview card.
    private var cardness: SpringValue
    private var opacity = SpringValue(1)
    private var scale = SpringValue(1)
    public var reduceMotion: Bool
    /// The ghost has a content preview for its card. Without one the card
    /// stays folded (an empty card is a large grey box): the ghost is the
    /// compact tab until a preview arrives, then unfolds to the card it was
    /// asked for.
    public var hasPreview: Bool {
        get { preview }
        set { mutate { cmux_tab_drag_ghost_motion_set_has_preview(&$0, newValue ? 1 : 0) } }
    }
    private var preview = true
    /// The cardness the last target asked for, preview or not.
    private var requestedCardness: CGFloat
    /// The pointer's x at the last target that named one (``setTarget(_:cardness:opacity:scale:jump:velocity:pointerX:)``).
    private var pointerX: CGFloat?

    /// Spring for jumps between targets (`Motion` `.track`; `.settle` for a landing).
    public var rectSpring: SpringParameters
    /// Spring for card <-> inline morph, opacity and scale (`Motion` `.appear`).
    public var morphSpring: SpringParameters

    public init(rect: CGRect, cardness: CGFloat, reduceMotion: Bool = false,
                rectSpring: SpringParameters = MotionSpring.track.base, morphSpring: SpringParameters = MotionSpring.appear.base) {
        targetRect = rect
        self.cardness = SpringValue(cardness)
        requestedCardness = cardness
        self.reduceMotion = reduceMotion
        self.rectSpring = rectSpring
        self.morphSpring = morphSpring
    }

    private var presented: CmuxTabDragGhostPresented { cmux_tab_drag_ghost_motion_presented(state) }

    public var presentedRect: CGRect { presented.rect.cg }
    public var presentedCardness: CGFloat { presented.cardness }
    public var presentedOpacity: CGFloat { presented.opacity }
    public var presentedScale: CGFloat { presented.scale }

    /// Moves the target. `jump` marks a discontinuity (new mode, slot, or
    /// destination): the presented rect stays where it is and springs over.
    /// Without `jump` the ghost follows the target exactly. `velocity`
    /// (points per second) is the pointer's at a release: the ghost leaves
    /// with it instead of stopping dead, as far as it points at the target
    /// and cannot take an edge of the ghost past it (``step(_:)``).
    ///
    /// `pointerX`: the pointer's x this target follows. A jump from one strip slot to another (a held reorder passes a
    /// tab) springs only what the slot changed, its row and its size. The pointer's own travel since the last target
    /// is followed exactly first, as between two targets of one slot: sprung with the jump, it left the tab behind
    /// the pointer by as far as the pointer had gone since the last frame (79 pt after five refreshes with no frame)
    /// and let it creep back.
    public mutating func setTarget(_ rect: CGRect, cardness: CGFloat, opacity: CGFloat = 1, scale: CGFloat = 1, jump: Bool,
                                   velocity: CGVector = .zero, pointerX: CGFloat? = nil) {
        if jump, cardness == 0, requestedCardness == 0, let pointerX, let last = self.pointerX, pointerX != last {
            let followed = CmuxTabDragRect(targetRect.offsetBy(dx: pointerX - last, dy: 0))
            let (shownOpacity, shownScale) = (self.opacity.target, self.scale.target)
            mutate { cmux_tab_drag_ghost_motion_set_target(&$0, followed, 0, shownOpacity, shownScale, 0, CmuxTabDragPoint(x: 0, y: 0)) }
        }
        self.pointerX = pointerX
        mutate {
            cmux_tab_drag_ghost_motion_set_target(&$0, CmuxTabDragRect(rect), cardness, opacity, scale, jump ? 1 : 0,
                                                  CmuxTabDragPoint(x: velocity.dx, y: velocity.dy))
        }
    }

    /// Advances by `dt` seconds. Returns true while anything still moves.
    /// No edge of the ghost passes its target: each edge (the offsets `dx` and
    /// `dx + dw`, `dy` and `dy + dh`) starts the step with no more velocity
    /// than cannot pass it (`SpringParameters.admitted`).
    public mutating func step(_ dt: Double) -> Bool {
        mutate { cmux_tab_drag_ghost_motion_step(&$0, dt) != 0 }
    }

    public var isSettled: Bool { presented.settled != 0 }

    public mutating func snap() {
        mutate { cmux_tab_drag_ghost_motion_snap(&$0) }
    }

    /// The whole state for the C ABI.
    var state: CmuxTabDragGhostMotion {
        CmuxTabDragGhostMotion(
            target_rect: CmuxTabDragRect(targetRect), dx: .init(dx), dy: .init(dy), dw: .init(dw), dh: .init(dh),
            cardness: .init(cardness), opacity: .init(opacity), scale: .init(scale),
            requested_cardness: requestedCardness, rect_spring: .init(rectSpring), morph_spring: .init(morphSpring),
            reduce_motion: reduceMotion ? 1 : 0, has_preview: hasPreview ? 1 : 0)
    }

    private mutating func mutate<T>(_ body: (inout CmuxTabDragGhostMotion) -> T) -> T {
        var s = state
        let out = body(&s)
        targetRect = s.target_rect.cg
        (dx, dy, dw, dh) = (SpringValue(s.dx), SpringValue(s.dy), SpringValue(s.dw), SpringValue(s.dh))
        (cardness, opacity, scale) = (SpringValue(s.cardness), SpringValue(s.opacity), SpringValue(s.scale))
        requestedCardness = s.requested_cardness
        preview = s.has_preview != 0
        return out
    }
}

nonisolated extension CmuxTabDragRect {
    init(_ r: CGRect) { self.init(x: r.origin.x, y: r.origin.y, width: r.size.width, height: r.size.height) }
    var cg: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

nonisolated extension CmuxTabDragPoint {
    init(_ p: CGPoint) { self.init(x: p.x, y: p.y) }
    init(_ s: CGSize) { self.init(x: s.width, y: s.height) }
    var cg: CGPoint { CGPoint(x: x, y: y) }
}

private nonisolated extension CmuxTabDragSpring {
    init(_ s: SpringValue) { self.init(value: s.value, velocity: s.velocity, target: s.target) }
}

private nonisolated extension SpringValue {
    init(_ s: CmuxTabDragSpring) {
        self.init(s.value)
        velocity = s.velocity
        target = s.target
    }
}

private nonisolated extension CmuxTabDragSpringParameters {
    init(_ p: SpringParameters) { self.init(response: p.response, damping_fraction: p.dampingFraction) }
}
