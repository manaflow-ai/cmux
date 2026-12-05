import AppKit
import CmuxNextDesign

/// One chrome's view of its shown tab's automation lease (``BrowserAgentLeaseBoard``): while an agent drives
/// it, a thin border in the agent's color and its badge, which opens to "a12 is using this tab · Take Over"
/// under the pointer while the page dims; while the person holds it, the Hand back pill. Both float on the
/// chrome's overlay host (`PageFloatingOverlays`), above Chromium pages too. The board keeps one per chrome and renders it again
/// at each tab the chrome shows (`BrowserAgentLeaseBoard.follow(_:)`).
@MainActor
final class BrowserAgentLeasePresenter {
    private weak var chrome: BrowserChromeView?
    /// The board that keeps this presenter (it owns it, so weak).
    private weak var board: BrowserAgentLeaseBoard?
    private var observation: ObservationLoop?

    init(chrome: BrowserChromeView, board: BrowserAgentLeaseBoard) {
        self.chrome = chrome
        self.board = board
    }

    /// The card on `chrome`'s page, if an agent's lease shows there.
    static func card(on chrome: BrowserChromeView) -> BrowserAgentLeaseCard? {
        chrome.pageOverlays.views.lazy.compactMap { $0 as? BrowserAgentLeaseCard }.first
    }

    private static func border(on chrome: BrowserChromeView) -> BrowserAgentLeaseBorder? {
        chrome.pageOverlays.views.lazy.compactMap { $0 as? BrowserAgentLeaseBorder }.first
    }

    /// Renders the chrome's shown tab now and at each change of its lease.
    func follow() {
        observation?.cancel()
        observation = ObservationLoop { [weak self] in self?.render() }
    }

    private func render() {
        guard let chrome, let board else { return }
        let tabID = chrome.tab.id.rawValue
        guard let lease = board.lease(for: tabID) else {
            if let card = Self.card(on: chrome) { chrome.pageOverlays.remove(card) }
            if let border = Self.border(on: chrome) { chrome.pageOverlays.remove(border) }
            return
        }
        let color = board.color(lease.session)
        let mode: BrowserAgentLeaseCard.Mode = if lease.agentDrives {
            board.hoveredTab == tabID ? .takeOver : .badge
        } else {
            lease.agentWaits ? .agentWaits : .handBack
        }
        if lease.agentDrives, Self.border(on: chrome) == nil {
            // The border's dim goes under the card (overlays stack in the order they were added): a card
            // shown before the border (the Hand back pill) is made again above it.
            if let card = Self.card(on: chrome) { chrome.pageOverlays.remove(card) }
            _ = makeBorder(on: chrome)
        }
        let card = Self.card(on: chrome) ?? makeCard(on: chrome, board: board)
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
            let border = Self.border(on: chrome) ?? makeBorder(on: chrome)
            border.color = color
            border.dimmed = board.hoveredTab == tabID
        } else if let border = Self.border(on: chrome) {
            chrome.pageOverlays.remove(border)
        }
        chrome.syncPageOverlays()
    }

    private func makeCard(on chrome: BrowserChromeView, board: BrowserAgentLeaseBoard) -> BrowserAgentLeaseCard {
        let card = BrowserAgentLeaseCard()
        card.onTakeOver = { [weak chrome, weak board] in
            guard let chrome, let board else { return }
            board.run(.takeOver, on: chrome.tab.id.rawValue)
        }
        card.onHandBack = { [weak chrome, weak board] in
            guard let chrome, let board else { return }
            board.run(.handBack, on: chrome.tab.id.rawValue)
        }
        chrome.pageOverlays.add(card, placement: .topCenter)
        card.alphaValue = 0
        chrome.syncPageOverlays()
        Motion.overlays.animate(.fadeIn, in: card) { card.animator().alphaValue = 1 }
        return card
    }

    private func makeBorder(on chrome: BrowserChromeView) -> BrowserAgentLeaseBorder {
        let border = BrowserAgentLeaseBorder()
        chrome.pageOverlays.add(border, placement: .fill, passesThroughClicks: true)
        return border
    }
}
