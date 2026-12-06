import AppKit
import CmuxHomeCore

/// The action cards' live state (HomeActionCardRowProvider). The mapping draws each card in its
/// first state; this pass applies what the tag opener reports, and a click opens the build.
extension HomeProjection {
    func startActionCards() {
        controller.actionCardAction = { [weak self] ref in self?.actionCardTapped(ref) }
        controller.onDevBuildLink = { [weak self] tag, url in self?.devBuilds.open(tag, link: url) }
        devBuilds.onChange = { [weak self] in self?.refreshActionCards() }
        // An older opener's link opens where Home's links go (the cmux browser beside the pane), as before the card.
        devBuilds.openLink = { [weak self] url in self?.controller.onOpenLink(url, false) }
    }

    func stopActionCards() {
        controller.actionCardAction = nil
        controller.onDevBuildLink = nil
        devBuilds.onChange = nil
        devBuilds.stop()
    }

    func actionCardTapped(_ ref: PartRef) {
        guard !stopped, let store = controller.store,
              let message = store.state.conversation.messages.first(where: { $0.id == ref.messageId }),
              case .custom(let custom)? = message.parts[checked: ref.partIndex],
              let card = HomeActionCardRowProvider.payload(custom), let link = URL(string: card.url) else { return }
        switch card.kind {
        case .devBuild: devBuilds.open(card.id, link: link)
        }
    }

    /// Reapplies each card's live state; watches the newest cards' builds.
    func refreshActionCards() {
        guard !stopped, HomeActionCardRowProvider.installed else { return }
        let tags = controller.applyActionCardStates(devBuilds.states)
        devBuilds.watch(Array(tags.prefix(HomeDevBuildClient.maxWatches)))
    }
}
