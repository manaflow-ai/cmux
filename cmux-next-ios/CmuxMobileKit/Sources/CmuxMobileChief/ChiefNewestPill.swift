#if os(iOS)
import CmuxConversationUI
import CmuxMobileDesign
import SwiftUI
import UIKit

/// PagedList's newest-rows pill (`PagedListNewestPill`, `.up`: a chevron down and the count of
/// messages that arrived below the reader) in a Chief transcript, the Home Chief screen's and
/// New Message's embedded one. The transcript keeps its own layout and says when the reader is
/// away and how many arrived (`ConversationViewController.onNewestChange`); the pill is the
/// one every PagedList screen draws.
@MainActor
enum ChiefNewestPill {
    static func install(in conversation: ConversationViewController) {
        let container = conversation.newestIndicatorContainer
        guard container.subviews.isEmpty else { return }
        let model = Model()
        model.jump = { [weak conversation] in conversation?.jumpToNewest() }
        let host = UIHostingController(rootView: Root(model: model))
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        host.view.translatesAutoresizingMaskIntoConstraints = false
        conversation.addChild(host)
        container.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: container.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        host.didMove(toParent: conversation)
        conversation.onNewestChange = { state in
            model.unseen = state.unseen
            model.isAway = state.isAway
        }
    }

    @MainActor
    @Observable
    final class Model {
        var unseen = 0
        var isAway = false
        var jump: @MainActor () -> Void = {}
    }

    struct Root: View {
        let model: Model

        var body: some View {
            PagedListNewestPill(
                PagedListNewest(unseen: model.unseen, isAway: model.isAway, jump: model.jump),
                direction: .up
            )
        }
    }
}
#endif
