/// Sub-step within ``WindowRestorePhase/restoring(_:)``.
public nonisolated enum WindowRestoreStep: Equatable, Sendable {
    case reading
    case applying
    case givingUp
}

/// Launch restore lifecycle; writes stay blocked until `.restored(recordsInstalled: true)` (#26681).
public nonisolated enum WindowRestorePhase: Equatable, Sendable, CustomStringConvertible {
    case waitingLaunch
    case restoring(WindowRestoreStep)
    case restored(recordsInstalled: Bool)
    case gaveUp

    public var phaseLabel: String {
        switch self {
        case .waitingLaunch: "waitingLaunch"
        case .restoring(.reading): "restoring.reading"
        case .restoring(.applying): "restoring.applying"
        case .restoring(.givingUp): "restoring.giving_up"
        case .restored(recordsInstalled: true): "restored"
        case .restored(recordsInstalled: false): "restored.unread"
        case .gaveUp: "gaveUp"
        }
    }

    public var description: String { phaseLabel }

    public func canTransition(to next: Self) -> Bool {
        switch (self, next) {
        case (.waitingLaunch, .restoring(.reading)),
             (.gaveUp, .restoring(.reading)),
             (.restoring(.reading), .waitingLaunch),
             (.restoring(.reading), .restoring(.givingUp)),
             (.restoring(.reading), .restoring(.applying)),
             (.restoring(.givingUp), .gaveUp),
             (.restoring(.applying), .restored),
             (.restored(recordsInstalled: true), .restored(recordsInstalled: false)):
            true
        default:
            false
        }
    }
}
