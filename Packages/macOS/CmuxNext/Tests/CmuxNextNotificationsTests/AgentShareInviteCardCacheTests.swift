import AppKit
import CmuxNextDaemon
@testable import CmuxNextNotifications
import Testing

@MainActor
struct AgentShareInviteCardCacheTests {
    private final class StubModel: AgentShareInviteSheetModeling {
        var account = ""
        var role = "talk"
        var rows: [AgentShareInviteRow] = []
        var inviteLink: String? = "https://cmux.example/invite/abc"
        var copied = false
        var status: String?
        var removing: Set<String> = []
        var canInvite = false

        var title: String { "Invite People" }
        var intro: String { "Share this chat." }
        var accountPlaceholder: String { "Email or @handle" }
        var inviteTitle: String { "Invite" }
        var roleDetail: String { "Can send messages." }
        var removeTitle: String { "Remove" }
        var emptyText: String { "No invitees yet." }
        var removeNote: String { "Removed people lose access." }
        var closeTitle: String { "Close" }
        var copyLinkTitle: String { "Copy Invite Link" }
        var copiedTitle: String { "Copied" }

        func roleTitle(_ role: String) -> String { role }
        func rowDetail(_ row: AgentShareInviteRow) -> String { row.role }
        func removeAccessibilityLabel(_ account: String) -> String { "Remove \(account)" }
        func invite() async {}
        func remove(_ account: String) async {}
        func copyLink() {}
    }

    @Test func skipsRedundantStatusAndLinkWritesAcrossRepeatedUpdates() {
        let model = StubModel()
        let icon = NSImage(size: NSSize(width: 12, height: 12))
        let card = AgentShareInviteCard(model: model, closeImage: icon)

        let statusBaseline = card.statusWriteCount
        let linkBaseline = card.linkStateWriteCount
        #expect(statusBaseline == 1)
        #expect(linkBaseline == 1)

        // Repeat update with unchanged status and inviteLink writes neither.
        card.update()
        card.update()
        #expect(card.statusWriteCount == statusBaseline)
        #expect(card.linkStateWriteCount == linkBaseline)

        // Setting status error invalidates status write guard only.
        model.status = "Invalid account"
        card.update()
        #expect(card.statusWriteCount == statusBaseline + 1)
        #expect(card.linkStateWriteCount == linkBaseline)

        // Clearing inviteLink updates link state once, then hits guard.
        model.inviteLink = nil
        card.update()
        #expect(card.linkStateWriteCount == linkBaseline + 1)
        card.update()
        #expect(card.linkStateWriteCount == linkBaseline + 1)
    }
}
