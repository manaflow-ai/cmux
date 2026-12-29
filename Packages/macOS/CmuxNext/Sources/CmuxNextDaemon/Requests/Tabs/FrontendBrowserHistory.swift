public import CmuxNextCompat

public typealias FrontendBrowserHistory = CmuxNextCompat.FrontendBrowserHistory

/// A frontend browser tab's stored session history, nil when none.
extension GetFrontendBrowserHistoryRequest {
    public struct Response: Decodable, Sendable, Equatable {
        public var history: FrontendBrowserHistory?
    }
}
