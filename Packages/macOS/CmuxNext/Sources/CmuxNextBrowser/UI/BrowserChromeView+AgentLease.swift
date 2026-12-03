import AppKit
import CmuxNextDesign

// The shown tab's automation lease on its page (BrowserAgentLeaseBoard): while an agent drives it, a
// thin border in the agent's color and its badge, which opens to "a12 is using this tab · Take Over"
// under the pointer; while the person holds it, the Hand back pill. Both float on the overlay host
// (`PageFloatingOverlays`), above Chromium pages too.
extension BrowserChromeView {
    /// The card on this page, if an agent's lease shows.
    var agentLeaseCard: BrowserAgentLeaseCard? {
        pageOverlays.views.lazy.compactMap { $0 as? BrowserAgentLeaseCard }.first
    }

    private var agentLeaseBorder: BrowserAgentLeaseBorder? {
        pageOverlays.views.lazy.compactMap { $0 as? BrowserAgentLeaseBorder }.first
    }

    /// Starts following the shown tab's lease (each `attach`).
    func followAgentLease() {
        BrowserAgentLeaseBoard.shared.track(self)
        agentLeaseObservation = ObservationLoop { [weak self] in self?.renderAgentLease() }
    }

    private func renderAgentLease() {
        let board = BrowserAgentLeaseBoard.shared
        let tabID = tab.id.rawValue
        guard let lease = board.lease(for: tabID) else {
            if let card = agentLeaseCard { pageOverlays.remove(card) }
            if let border = agentLeaseBorder { pageOverlays.remove(border) }
            return
        }
        let color = board.color(lease.session)
        let mode: BrowserAgentLeaseCard.Mode = if lease.agentDrives {
            board.hoveredTab == tabID ? .takeOver : .badge
        } else {
            lease.agentWaits ? .agentWaits : .handBack
        }
        let card = agentLeaseCard ?? makeAgentLeaseCard()
        card.show(.init(agent: lease.agent, color: color, mode: mode))
        let refusals = board.refusedInputs[tabID] ?? 0
        if card.answeredTab != tabID {
            // Another tab in this chrome: its earlier refusals are not new.
            card.answeredTab = tabID
            card.answeredRefusals = refusals
        }
        if refusals != card.answeredRefusals {
            if refusals > card.answeredRefusals, lease.agentDrives { card.answerRefusedInput() }
            card.answeredRefusals = refusals
        }
        if lease.agentDrives {
            let border = agentLeaseBorder ?? makeAgentLeaseBorder()
            border.color = color
        } else if let border = agentLeaseBorder {
            pageOverlays.remove(border)
        }
        syncPageOverlays()
    }

    private func makeAgentLeaseCard() -> BrowserAgentLeaseCard {
        let card = BrowserAgentLeaseCard()
        let board = BrowserAgentLeaseBoard.shared
        card.onTakeOver = { [weak self] in
            guard let self else { return }
            board.run(.takeOver, on: tab.id.rawValue)
        }
        card.onHandBack = { [weak self] in
            guard let self else { return }
            board.run(.handBack, on: tab.id.rawValue)
        }
        pageOverlays.add(card, placement: .topCenter)
        card.alphaValue = 0
        syncPageOverlays()
        Motion.overlays.animate(.fadeIn, in: card) { card.animator().alphaValue = 1 }
        return card
    }

    private func makeAgentLeaseBorder() -> BrowserAgentLeaseBorder {
        let border = BrowserAgentLeaseBorder()
        pageOverlays.add(border, placement: .fill, passesThroughClicks: true)
        return border
    }
}
