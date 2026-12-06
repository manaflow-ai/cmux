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
}
