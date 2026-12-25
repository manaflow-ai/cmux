import Foundation
import Observation

/// Shared by all windows. Later hides the offer only for this launch.
/// Only closing a successfully presented setup records completion.
@MainActor @Observable
package final class WorkStyleNotice {
    package static let id = "onboarding.workStyle"
    private var offered: Bool

    package init(offered: Bool) { self.offered = offered }

    package var card: SidebarNoticeCard? {
        guard offered else { return nil }
        return SidebarNoticeCard(
            id: Self.id,
            title: String(localized: "setup.explore", defaultValue: "Explore cmux v2", bundle: .localizedModule),
            detail: String(localized: "setup.workStyle", defaultValue: "Set up your work style", bundle: .localizedModule),
            actions: [
                .init(id: "setup", title: String(localized: "setup.open", defaultValue: "Set up", bundle: .localizedModule), prominent: true),
                .init(id: "later", title: String(localized: "setup.later", defaultValue: "Later", bundle: .localizedModule)),
            ]
        )
    }

    package func offer() { offered = true }

    package func dismiss() { offered = false }

    package func respond(to action: String, show: () -> Void) {
        guard offered else { return }
        switch action {
        case "setup": show()
        case "later": dismiss()
        default: break
        }
    }
}
