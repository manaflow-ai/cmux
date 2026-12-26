public import Foundation

/// One invited account row in Invite People (`AgentShareInviteSheetModel.Row`).
public nonisolated struct AgentShareInviteRow: Hashable, Identifiable, Sendable {
    public var account: String
    public var role: String
    public var joined: Bool

    public var id: String { account }

    public init(account: String, role: String, joined: Bool) {
        self.account = account
        self.role = role
        self.joined = joined
    }
}

/// View-facing seam of `AgentShareInviteSheetModel` so `CmuxNextNotifications` renders Invite People
/// without depending on `CmuxNextDaemonService`.
@MainActor
public protocol AgentShareInviteSheetModeling: AnyObject {
    var account: String { get set }
    var role: String { get set }
    var rows: [AgentShareInviteRow] { get }
    var inviteLink: String? { get }
    var copied: Bool { get }
    var status: String? { get }
    var removing: Set<String> { get }
    var canInvite: Bool { get }

    var title: String { get }
    var intro: String { get }
    var accountPlaceholder: String { get }
    var inviteTitle: String { get }
    var roleDetail: String { get }
    var removeTitle: String { get }
    var emptyText: String { get }
    var removeNote: String { get }
    var closeTitle: String { get }
    var copyLinkTitle: String { get }
    var copiedTitle: String { get }

    func roleTitle(_ role: String) -> String
    func rowDetail(_ row: AgentShareInviteRow) -> String
    func removeAccessibilityLabel(_ account: String) -> String
    func invite() async
    func remove(_ account: String) async
    func copyLink()
}
