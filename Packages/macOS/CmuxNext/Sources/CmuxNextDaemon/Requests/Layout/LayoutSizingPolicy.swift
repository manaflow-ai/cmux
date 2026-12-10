import Foundation

/// Split sizing policy sent atomically on split creation (`split-sizing-policy-v1`).
public enum SplitSizingPolicy: String, Sendable, Hashable, Codable {
    case even
    case halve
}

/// Close sizing policy sent atomically on tab/pane/group close (`close-sizing-policy-v1`).
public struct CloseSizingPolicy: Sendable, Hashable, Codable {
    public var even: Bool
    public var fitColumns: Bool

    public init(even: Bool = false, fitColumns: Bool = false) {
        self.even = even
        self.fitColumns = fitColumns
    }

    enum CodingKeys: String, CodingKey {
        case even
        case fitColumns = "fit_columns"
    }
}

/// Wraps any `DaemonRequest` to append strictly additive optional layout-race wire fields
/// (`expected_layout_revision`, `sizing`, `close_sizing`) without altering generated request types.
struct RequestWithExtras<Base: DaemonRequest>: DaemonRequest {
    typealias Response = Base.Response
    static var command: String { Base.command }
    static var requiredCapability: String? { Base.requiredCapability }

    var base: Base
    var expectedLayoutRevision: UInt64?
    var sizing: SplitSizingPolicy?
    var closeSizing: CloseSizingPolicy?

    init(
        base: Base,
        expectedLayoutRevision: UInt64? = nil,
        sizing: SplitSizingPolicy? = nil,
        closeSizing: CloseSizingPolicy? = nil
    ) {
        self.base = base
        self.expectedLayoutRevision = expectedLayoutRevision
        self.sizing = sizing
        self.closeSizing = closeSizing
    }

    enum CodingKeys: String, CodingKey {
        case expectedLayoutRevision = "expected_layout_revision"
        case sizing
        case closeSizing = "close_sizing"
    }

    func encode(to encoder: any Encoder) throws {
        try base.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(expectedLayoutRevision, forKey: .expectedLayoutRevision)
        try c.encodeIfPresent(sizing, forKey: .sizing)
        try c.encodeIfPresent(closeSizing, forKey: .closeSizing)
    }
}
