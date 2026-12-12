public import Foundation

extension MobileHostSupervisor {
    /// Why ``setSessionExposure(sessionID:allowed:)`` did not change a chat's Remote Control exposure.
    public enum SessionExposureError: Error, LocalizedError, Equatable, Sendable {
        case hostUnavailable
        case rejected(String)
        case timedOut

        public var errorDescription: String? {
            switch self {
            case .hostUnavailable: return "cmux-mobile-host is not running"
            case let .rejected(reason): return reason
            case .timedOut: return "cmux-mobile-host did not confirm the Remote Control change"
            }
        }
    }
}
