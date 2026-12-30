/// Shared notification category and action identifiers read by `DesktopNotifier` without depending
/// on `CmuxNextAgentPane` or `CmuxNextMobileHost`.
public nonisolated struct NotificationBannerIdentifiers {
    public init() {}

    public static let iphonePairReviewAction = "cmux.iphone.pair.review"
    public static let approvalCategory = "cmux.notification.approval"
    public static let approvalAlwaysCategory = "cmux.notification.approval.always"
    public static let approvalAllowAction = "cmux.notification.approval.allow-once"
    public static let approvalAlwaysAction = "cmux.notification.approval.allow-always"
    public static let approvalDenyAction = "cmux.notification.approval.deny"

    /// A banner action's answer: true for Allow once, false for Deny, nil for any other action.
    public static func approvalDecision(_ action: String) -> Bool? {
        action == approvalAllowAction ? true : action == approvalDenyAction ? false : nil
    }

    /// Whether a banner action is Always allow.
    public static func isApprovalAlways(_ action: String) -> Bool {
        action == approvalAlwaysAction
    }
}
