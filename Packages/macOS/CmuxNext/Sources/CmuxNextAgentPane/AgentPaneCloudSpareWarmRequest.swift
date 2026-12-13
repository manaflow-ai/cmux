public import CmuxNextCloud
import Foundation

/// `cloud.spare.warm {size?}`: the composer's Cloud options pre-warms a paused spare of the picked
/// machine size (`sm`..`2xl`) before Send. Fire-and-forget; no gesture, and does not touch the page.
public nonisolated struct AgentPaneCloudSpareWarmRequest: Equatable, Sendable {
    public static let methods: Set<String> = ["cloud.spare.warm"]

    /// Concrete ladder size to pre-warm; nil falls back to Settings > Cloud > Default Machine Size.
    public let size: CloudChatSize?

    public init(size: CloudChatSize? = nil) { self.size = size }

    init?(method: String, params: [String: Any]?) {
        let params = params ?? [:]
        guard Self.methods.contains(method), Set(params.keys).isSubset(of: ["size"]) else { return nil }
        if let value = params["size"] {
            guard let raw = value as? String, let size = CloudChatSize(rawValue: raw) else { return nil }
            self.size = size
        } else {
            self.size = nil
        }
    }
}
