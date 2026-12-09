import CmuxHomeCore

/// The introduction's cards (HomeIntroCardRowProvider): a click names the row and its element to the host.
extension HomeProjection {
    func introCardClicked(_ ref: PartRef, _ element: String) {
        guard !stopped, let row = shown.first(where: { HomeMapping.id($0, aliases: aliases) == ref.messageId })?.introRow else { return }
        onIntroCard?(row.id, element)
    }
}
