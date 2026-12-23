import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import Foundation
#if DEBUG || CMUX_BENCH_HOOKS

/// What stands under a row whose buttons come in the gap there, the page's own place for them (webviews `metalRows`): the gap to
/// the next row that takes room, the words under its bubble that the buttons go under (conversation.css `.cv-user__status`),
/// whether that row is a prompt, and whether it is the running turn's line.
nonisolated struct AgentPaneMetalPageBelow: Equatable, Sendable {
    /// Under the chat's last row the gap is a turn's.
    var gap = 32.0, words = 0.0, prompt = false, live = false
    /// Send now, at the end of its buttons' line.
    var send = ""

    /// How far under a bubble its buttons' line starts: they are in the middle of the gap, and of 24 over the running turn's
    /// line however far that is (`.acpmux-row--before-indicator`).
    var drop: Double { words + ((live ? 24 : gap) - 28) / 2 }

    init() {}

    init(_ rows: some Sequence<AgentPaneMetalPageRow>) {
        for row in rows where !row.takesNoLine {
            if row.quiet == true {
                if row.sends { send = row.label ?? "" }
                continue
            }
            if row.k == .end { return }
            if row.k == .note, row.trailing == true {
                words += (row.above ?? 4) + 16
            } else {
                (gap, prompt, live) = (row.above ?? 32, row.k == .prompt, row.k == .live || row.k == .head && row.state == "running")
                return
            }
        }
    }
}

nonisolated extension AgentPaneMetalPageRow {
    /// A waiting prompt's Send now, or its Sending while that is asked for.
    var sends: Bool { k == .note && trailing == true && quiet == true && (toggle != nil || look == "send") }

    /// Its buttons come in the gap under it.
    var offersBelow: Bool { (buttons ?? []).isEmpty == false && (k == .prompt || k == .footer && quiet == true) }

    /// Its buttons and its time. The buttons of a reply that draws no footer are over the gap's top.
    func offer(over below: AgentPaneMetalPageBelow) -> RowOffer? {
        let buttons = (buttons ?? []).compactMap { button in
            button.icon.map { RowOffer.Button(id: button.id, icon: $0, label: button.label, isOn: button.on == true, isOff: button.disabled == true,
                                              tip: button.tip ?? "", help: button.help ?? "") }
        }
        switch k {
        case .prompt where !buttons.isEmpty:
            // Between two prompts that follow each other there is no room for a line of buttons.
            return RowOffer(buttons, at: at, place: below.gap <= 8 ? .beside : .under(below.drop), before: below.send)
        case .footer: return RowOffer(buttons, at: at, place: quiet == true ? .under(below.prompt ? 0.5 : -2) : .line)
        default: return nil
        }
    }
}

nonisolated extension AgentPaneMetalPageList {
    /// The row over `index` whose buttons stand in the gap that ends there, and what they stand over.
    func offering(over index: Int) -> (at: Int, below: AgentPaneMetalPageBelow)? {
        guard let at = rows[..<index].lastIndex(where: { $0.offersBelow || !($0.takesNoLine || $0.k == .note && ($0.trailing == true || $0.quiet == true)) }),
              rows[at].offersBelow else { return nil }
        return (at, below(at))
    }

    func below(_ index: Int) -> AgentPaneMetalPageBelow {
        rows[index].offersBelow ? AgentPaneMetalPageBelow(rows[(index + 1)...]) : AgentPaneMetalPageBelow()
    }

    /// The words under a prompt from `index` on that stand in its buttons' line, and how far before the edge they end.
    func waiting(from index: Int) -> (at: Int, past: Double?)? {
        rows[index...].prefix { $0.k == .note && $0.trailing == true }.firstIndex { $0.quiet == true && !$0.isSince }.map { ($0, past($0)) }
    }

    /// How far before the bubble's edge words in its buttons' line end: where its time does, at the buttons, or Send now on the
    /// edge. nil: words with a line of their own.
    func past(_ index: Int) -> Double? {
        let row = rows[index]
        guard row.k == .note, row.trailing == true, row.quiet == true, !row.isSince else { return nil }
        guard !row.sends else { return 0 }
        return Double(rows[..<index].last { $0.k == .prompt }?.buttons?.count ?? 0) * 24 - 4
    }
}
#endif
