import AppKit
import CmuxHomeCore

/// The failed-turn cards' view state (HomeTurnFailureRowProvider): Details open, Copy error done, and
/// whether Retry shows. The stateless mapping draws each card closed; this pass applies the state.
extension HomeProjection {
    /// The Chief can name the exact question that failed. A report or a
    /// later question can arrive before the failure. Never redirect a
    /// named retry to that newer message, even if the target is offscreen.
    func turnFailureRetryTarget(_ message: ID) -> ID? {
        let items = shown
        guard let (offset, failure) = items.enumerated().first(where: {
            HomeMapping.id($0.element, aliases: aliases) == message
        }) else { return nil }
        let earlier = items.prefix(offset)
        if let target = failure.replyTo?.message {
            guard let item = earlier.last(where: { $0.messageID == target }) else { return nil }
            let id = HomeMapping.id(item, aliases: aliases)
            return canRetryChiefTurn(id) ? id : nil
        }
        for item in earlier.reversed() where item.author == me {
            let id = HomeMapping.id(item, aliases: aliases)
            return canRetryChiefTurn(id) ? id : nil
        }
        return nil
    }

    func turnFailureAction(_ ref: PartRef, _ action: HomeTurnFailureRowProvider.Action) {
        guard !stopped, let store = controller.store,
              let message = store.state.conversation.messages.first(where: { $0.id == ref.messageId }),
              case .custom(let custom)? = message.parts[checked: ref.partIndex],
              let card = HomeTurnFailureRowProvider.payload(custom) else { return }
        var local = turnFailureCards[ref.messageId] ?? .init()
        switch action {
        case .signIn:
            onChiefSignIn?(HomeTurnFailure.agent(card.detail))
        case .retry:
            if let target = turnFailureRetryTarget(ref.messageId) { retryChiefTurn(target) }
        case .copy:
            copyText(card.detail)
            local.copied = true
        case .details:
            local.open.toggle()
        }
        turnFailureCards[ref.messageId] = local
        refreshTurnFailureStates()
    }

    /// Reapplies each shown card's state after an owner refresh (the mapping draws it closed).
    func refreshTurnFailureStates() {
        guard !stopped, let store = controller.store else { return }
        for message in store.state.conversation.messages {
            for (index, part) in message.parts.enumerated() {
                guard case .custom(let custom) = part, let card = HomeTurnFailureRowProvider.payload(custom) else { continue }
                var local = turnFailureCards[message.id] ?? .init()
                local.retry = turnFailureRetryTarget(message.id) != nil
                local.signIn = onChiefSignIn != nil && card.signedOut
                guard local != card.local,
                      let next = HomeTurnFailureRowProvider.custom(.init(title: card.title, detail: card.detail, local: local, signedOut: card.signedOut, expired: card.expired))
                else { continue }
                controller.dispatch(.setCustomPart(message.id, index, next))
            }
        }
    }
}
