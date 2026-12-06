import AppKit
import CmuxHomeCore

/// The action cards' live state (HomeActionCardRowProvider). The mapping draws each card in its
/// first state; this pass applies what the tag opener reports, and a click opens the build.
extension HomeProjection {
    func startActionCards() {
        controller.actionCardAction = { [weak self] ref in self?.actionCardTapped(ref) }
        controller.onDevBuildLink = { [weak self] tag, url in self?.devBuilds.open(tag, link: url) }
        devBuilds.onChange = { [weak self] in self?.refreshActionCards() }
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

    /// Reapplies each card's live state and the chosen look; watches the newest cards' builds.
    func refreshActionCards() {
        guard !stopped, let store = controller.store, HomeActionCardRowProvider.installed else { return }
        var newest: [String] = []
        for message in store.state.conversation.messages.reversed() {
            for (index, part) in message.parts.enumerated() {
                guard case .custom(let custom) = part, custom.kind == HomeActionCardRowProvider.kind,
                      var card = HomeActionCardRowProvider.payload(custom) else { continue }
                if !newest.contains(card.id) { newest.append(card.id) }
                let state = devBuilds.states[card.id] ?? card.state
                guard state != card.state else { continue }
                card.state = state
                guard let next = HomeActionCardRowProvider.custom(card) else { continue }
                controller.dispatch(.setCustomPart(message.id, index, next))
            }
        }
        devBuilds.watch(Array(newest.prefix(HomeDevBuildClient.maxWatches)))
    }
}
