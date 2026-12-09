import AppKit

extension ChatController {
    /// A click on an element of an introduction card goes to the projection (`introCardAction`).
    func introCardClicked(at point: CGPoint) -> Bool {
        guard let hit = demo?.hit(point), case .custom(let custom) = hit.row.part,
              let card = HomeIntroCardRowProvider.card(custom),
              let element = HomeIntroCardRowProvider.hit(at: CGPoint(x: point.x - hit.body.minX, y: point.y - hit.body.minY),
                                                         card, width: hit.body.width)
        else { return false }
        introCardAction?(hit.row.ref, element)
        return true
    }
}
