import Foundation

public extension MobileHostSupervisor {
    enum SessionExposureError: Error, LocalizedError, Equatable, Sendable {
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
