import Foundation

// `cloud-conversations-v1` commands (plans/cmux-next/home-cloud-proxy.md
// section 4). The daemon only transports: ConversationDO owns each cloud
// conversation and UserDO owns the inbox. Trusted local connections only.

extension CloudConversationSubscribeRequest {
    /// The daemon holds at most this many conversation subscriptions (`too_many_subscriptions`).
    public static let maxSubscriptions = 64
}
