public import CmuxNextCompat

public typealias DaemonStartFailure = CmuxNextCompat.DaemonStartFailure

extension DaemonError {
    /// The daemon refused, or could not start, because the volume under its state is full (SQLite's
    /// "database or disk is full", ENOSPC; restore fuzz h2 and h3). The person reads that reason in
    /// their language; a scripted caller still gets this error.
    public var isDiskFull: Bool {
        switch self {
        case .command(_, let message, _, let details, _):
            if DaemonStartFailure.saysDiskFull(message) { return true }
            guard case .object(let fields)? = details, let reason = fields["reason"]?.stringValue else { return false }
            return DaemonStartFailure.saysDiskFull(reason)
        case .launchFailed(let detail):
            return DaemonStartFailure.saysDiskFull(detail)
        default:
            return false
        }
    }
}
