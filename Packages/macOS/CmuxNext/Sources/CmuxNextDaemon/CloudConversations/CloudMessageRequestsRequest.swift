import Foundation

// The DaemonWireTypes plugin generates the `cloud-requests-list` request (CloudMessageRequestsRequest).

/// `cloud-requests-list` data, newest first.
public struct CloudMessageRequests: Decodable, Sendable, Equatable {
    public var requests: [CloudMessageRequest]
    public init(requests: [CloudMessageRequest]) { self.requests = requests }
}
