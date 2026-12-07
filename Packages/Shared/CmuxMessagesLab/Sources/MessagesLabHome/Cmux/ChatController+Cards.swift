import AppKit

extension ChatController {
    /// A click on a chat card's button or thumbnail (HomeCardRowProvider): the projection acts on it
    /// (HomeProjection+Cards.swift). False when the point is on no part of a card that takes clicks.
    func cardClicked(at point: CGPoint) -> Bool {
        guard let hit = demo?.hit(point), case .custom(let custom) = hit.row.part,
              let card = HomeCardRowProvider.payload(custom),
              let action = HomeCardLayout(card, width: hit.body.width).action(at: CGPoint(x: point.x - hit.body.minX, y: point.y - hit.body.minY))
        else { return false }
        cardAction?(hit.row.ref, action)
        return true
    }
}
