import AppKit

extension ChatController {
    /// A click anywhere on an action card's glass goes to the projection (`actionCardAction`):
    /// the whole card is the button.
    func actionCardClicked(at point: CGPoint) -> Bool {
        guard let hit = demo?.hit(point), case .custom(let custom) = hit.row.part,
              let card = HomeActionCardRowProvider.payload(custom) else { return false }
        let local = CGPoint(x: point.x - hit.body.minX, y: point.y - hit.body.minY)
        guard HomeActionCardRowProvider.layout(card.style, width: hit.body.width).card.contains(local) else { return false }
        actionCardAction?(hit.row.ref)
        return true
    }

    /// Gives every action card of the conversation its live state from `states` (by card id), as one
    /// `setCustomPart` per card that changed. Returns the cards' ids, newest first.
    @discardableResult
    func applyActionCardStates(_ states: [String: HomeActionCardState]) -> [String] {
        guard let store else { return [] }
        var newest: [String] = []
        for message in store.state.conversation.messages.reversed() {
            for (index, part) in message.parts.enumerated() {
                guard case .custom(let custom) = part, custom.kind == HomeActionCardRowProvider.kind,
                      var card = HomeActionCardRowProvider.payload(custom) else { continue }
                if !newest.contains(card.id) { newest.append(card.id) }
                let state = states[card.id] ?? card.state
                guard state != card.state else { continue }
                card.state = state
                guard let next = HomeActionCardRowProvider.custom(card) else { continue }
                dispatch(.setCustomPart(message.id, index, next))
            }
        }
        return newest
    }
}
