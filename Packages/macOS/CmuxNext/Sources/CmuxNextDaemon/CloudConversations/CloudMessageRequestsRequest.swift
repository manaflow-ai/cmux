import Foundation

// `cloud-requests-list` (`CloudMessageRequestsRequest`) is generated from the schema
// (cmux-tui/bindings/codegen/swift_app/bindings.json); its reply stays here.

/// `cloud-requests-list` data, newest first.
public struct CloudMessageRequests: Decodable, Sendable, Equatable {
    public var requests: [CloudMessageRequest]
    public init(requests: [CloudMessageRequest]) { self.requests = requests }
}
