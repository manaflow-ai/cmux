/// Whether a window's overlay layout pass needs Chromium page geometry refreshed at the end.
public nonisolated enum WindowOverlayPageUpdateNeed: Equatable, Sendable {
    case none
    case normal
    case forced

    public mutating func merge(_ other: Self) {
        if self == .forced || other == .forced {
            self = .forced
        } else if other == .normal {
            self = .normal
        }
    }
}

/// Dirty flags accumulated while ``WindowOverlayPhase`` is in `.inLayout`.
public nonisolated struct WindowOverlayLayoutDirty: Equatable, Sendable {
    public var pageUpdate: WindowOverlayPageUpdateNeed
    public var rectsChanged: Bool
    public var evaluate: Bool
    public var geometry: Bool

    public init(pageUpdate: WindowOverlayPageUpdateNeed = .none,
                rectsChanged: Bool = false,
                evaluate: Bool = false,
                geometry: Bool = false) {
        self.pageUpdate = pageUpdate
        self.rectsChanged = rectsChanged
        self.evaluate = evaluate
        self.geometry = geometry
    }
}

/// Window overlay lifecycle phase; `.tornDown` absorbs every subsequent mutation.
/// Layout nesting (`depth`, `dirty`) stays orthogonal to `evaluating` so a layout pass triggered
/// inside `evaluate()` still defers cross-window mutations and restores `.evaluating` on exit.
public nonisolated enum WindowOverlayPhase: Equatable, Sendable, CustomStringConvertible {
    case idle
    case inLayout(depth: Int, dirty: WindowOverlayLayoutDirty, evaluating: Bool)
    case evaluating
    case tornDown

    public var isEvaluating: Bool {
        switch self {
        case .evaluating, .inLayout(_, _, true): true
        case .idle, .inLayout(_, _, false), .tornDown: false
        }
    }

    public var layoutDepth: Int {
        if case .inLayout(let depth, _, _) = self { depth } else { 0 }
    }

    public var phaseLabel: String {
        switch self {
        case .idle: "idle"
        case .inLayout(let depth, _, false): "inLayout(\(depth))"
        case .inLayout(let depth, _, true): "inLayout(\(depth)).evaluating"
        case .evaluating: "evaluating"
        case .tornDown: "tornDown"
        }
    }

    public var description: String { phaseLabel }

    public mutating func beginLayout(initialPageUpdate: WindowOverlayPageUpdateNeed = .none) {
        switch self {
        case .idle:
            self = .inLayout(depth: 1, dirty: WindowOverlayLayoutDirty(pageUpdate: initialPageUpdate), evaluating: false)
        case .evaluating:
            self = .inLayout(depth: 1, dirty: WindowOverlayLayoutDirty(pageUpdate: initialPageUpdate), evaluating: true)
        case .inLayout(let depth, var dirty, let evaluating):
            dirty.pageUpdate.merge(initialPageUpdate)
            self = .inLayout(depth: depth + 1, dirty: dirty, evaluating: evaluating)
        case .tornDown:
            break
        }
    }

    public mutating func endLayout() -> WindowOverlayLayoutDirty? {
        guard case .inLayout(let depth, let dirty, let evaluating) = self else { return nil }
        if depth > 1 {
            self = .inLayout(depth: depth - 1, dirty: dirty, evaluating: evaluating)
            return nil
        }
        self = evaluating ? .evaluating : .idle
        return dirty
    }

    public mutating func resetLayout() -> WindowOverlayLayoutDirty? {
        guard case .inLayout(_, let dirty, let evaluating) = self else { return nil }
        self = evaluating ? .evaluating : .idle
        return dirty
    }

    public mutating func recordInLayout(_ mutate: (inout WindowOverlayLayoutDirty) -> Void) -> Bool {
        guard case .inLayout(let depth, var dirty, let evaluating) = self else { return false }
        mutate(&dirty)
        self = .inLayout(depth: depth, dirty: dirty, evaluating: evaluating)
        return true
    }

    public mutating func beginEvaluating() -> Bool {
        guard case .idle = self else { return false }
        self = .evaluating
        return true
    }

    public mutating func endEvaluating() {
        switch self {
        case .evaluating:
            self = .idle
        case .inLayout(let depth, let dirty, true):
            self = .inLayout(depth: depth, dirty: dirty, evaluating: false)
        case .idle, .inLayout(_, _, false), .tornDown:
            break
        }
    }

    public mutating func tearDown() {
        self = .tornDown
    }
}
