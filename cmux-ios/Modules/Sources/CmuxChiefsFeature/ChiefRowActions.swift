import CmuxDesignSystem
import CmuxDomain
import CmuxPagedList
import SwiftUI

/// What a row's swipe and long-press menu can do, through the Chief port. Only the actions the
/// repository offers for a Chief are drawn (``ChiefRepository/offers(_:for:)``).
@MainActor
struct ChiefRowActions {
    let chiefs: any ChiefRepository
    /// A change the repository refused.
    let report: @MainActor (UserFacingError) -> Void
    /// Delete Conversation from List asks first.
    let askToDelete: @MainActor (Chief) -> Void

    func offers(_ action: ChiefListAction, _ chief: Chief) -> Bool {
        chiefs.offers(action, for: chief)
    }

    func markRead(_ chief: Chief) {
        let chiefs = chiefs
        Task { await chiefs.markRead(chief.id) }
    }

    func markUnread(_ chief: Chief) {
        let chiefs = chiefs
        run { try await chiefs.markUnread(chief.id) }
    }

    func setPinned(_ pinned: Bool, _ chief: Chief) {
        Haptics.selection()
        let chiefs = chiefs
        run { try await chiefs.setPinned(pinned, for: chief.id) }
    }

    func setMuted(_ muted: Bool, _ chief: Chief) {
        let chiefs = chiefs
        run { try await chiefs.setMuted(muted, for: chief.id) }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        let report = report
        Task {
            do {
                try await work()
            } catch {
                report(error as? UserFacingError ?? UserFacingError(title: String(localized: "Something went wrong")))
            }
        }
    }

    /// A row's trailing swipe actions, outermost first: Read or Unread, then Pin or Unpin, then
    /// Hide or Show Alerts. Trailing only, and a full swipe runs none: a rightward swipe is never
    /// the list's.
    func swipe(_ chief: Chief) -> [PagedListAction] {
        var result: [PagedListAction] = []
        if offers(.read, chief) {
            if chief.isUnread {
                result.append(PagedListAction("Read", systemImage: "message", tint: ChiefsPalette.swipeRead.color) {
                    markRead(chief)
                })
            } else {
                result.append(PagedListAction("Unread", systemImage: "message.badge", tint: ChiefsPalette.swipeRead.color) {
                    markUnread(chief)
                })
            }
        }
        if offers(.pin, chief) {
            let pin = !chief.isPinned
            result.append(PagedListAction(pin ? "Pin" : "Unpin", systemImage: pin ? "pin" : "pin.slash", tint: ChiefsPalette.swipePin.color) {
                setPinned(pin, chief)
            })
        }
        if offers(.alerts, chief) {
            let muted = chief.isMuted
            result.append(PagedListAction(
                muted ? "Show Alerts" : "Hide Alerts", systemImage: muted ? "bell" : "bell.slash", tint: ChiefsPalette.swipeAlerts.color
            ) {
                Haptics.selection()
                setMuted(!muted, chief)
            })
        }
        return result
    }
}

/// A row's (and a pinned tile's) long-press menu: Pin or Unpin, Mark as Read or Mark as Unread,
/// Hide or Show Alerts, then Delete Conversation from List.
struct ChiefRowMenu: View {
    let chief: Chief
    let actions: ChiefRowActions

    var body: some View {
        if actions.offers(.pin, chief) {
            Button(chief.isPinned ? "Unpin" : "Pin", systemImage: chief.isPinned ? "pin.slash" : "pin") {
                actions.setPinned(!chief.isPinned, chief)
            }
        }
        if actions.offers(.read, chief) {
            if chief.isUnread {
                Button("Mark as Read", systemImage: "message") { actions.markRead(chief) }
            } else {
                Button("Mark as Unread", systemImage: "message.badge") { actions.markUnread(chief) }
            }
        }
        if actions.offers(.alerts, chief) {
            Button(chief.isMuted ? "Show Alerts" : "Hide Alerts", systemImage: chief.isMuted ? "bell" : "bell.slash") {
                actions.setMuted(!chief.isMuted, chief)
            }
        }
        if actions.offers(.hide, chief) {
            Divider()
            Button("Delete Conversation from List", systemImage: "trash", role: .destructive) {
                actions.askToDelete(chief)
            }
            .accessibilityIdentifier("home.row.delete")
        }
    }
}
