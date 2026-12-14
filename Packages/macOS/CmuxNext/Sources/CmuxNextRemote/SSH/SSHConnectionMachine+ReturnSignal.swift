public import CmuxNextWakeups

extension SSHConnectionMachine.Wake {
    /// Each moment a dropped link is worth retrying, as its own wake reason.
    public init(_ signal: ReturnSignal) {
        switch signal {
        case .appActivated: self = .appActivated
        case .systemWake: self = .systemWake
        case .networkChanged: self = .networkChanged
        }
    }
}
