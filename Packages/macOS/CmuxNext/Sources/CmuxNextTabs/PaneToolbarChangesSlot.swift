import AppKit
import CmuxNextDesign

/// Slot model that reserves the `±` (`changes`) slot in a chat's native top-right toolbar when the chat
/// has no active diff so toggling diff on/off or switching between chats with and without edits never shifts
/// `[≡]` (`inspector`), `[+]`, or the pane's horizontal tabs (Leo 2026-12-27).
@MainActor
struct PaneToolbarChangesSlot {
    /// Expanded slot index in `buttons + nativeButtons` where the reserved `changes` slot sits;
    /// `nil` when `changes` is already present or the bar is not showing a chat's native tool row.
    let reservedAt: Int?
    let widths: [CGFloat]
    let order: [Int]

    private var slotWidth: CGFloat { PaneToolbarHeaderGlyph.side }

    init(pinnedCount: Int, nativeItems: [PaneTabRowTool]) {
        if !nativeItems.contains(where: { $0.id == "changes" }),
           nativeItems.contains(where: { $0.id == "chat-menu" }),
           let panelOffset = nativeItems.firstIndex(where: { $0.id == "inspector" || $0.id == "summary" }) {
            reservedAt = pinnedCount + panelOffset + 1
        } else {
            reservedAt = nil
        }
        widths = []
        order = []
    }

    init(items: [PaneToolbarItem], nativeItems: [PaneTabRowTool], allButtons: [TitlebarBandButton]) {
        let base = PaneToolbarChangesSlot(pinnedCount: items.count, nativeItems: nativeItems)
        let reserved = base.reservedAt
        var slotWidths = allButtons.map(\.preferredWidth)
        if let reserved { slotWidths.insert(PaneToolbarHeaderGlyph.side, at: reserved) }
        var ranked: [(rank: Int, index: Int)] = []
        for (index, item) in items.enumerated() {
            ranked.append((item.alwaysVisible ? -1 : PaneToolbarView.pinnedFoldRank, index))
        }
        for (offset, item) in nativeItems.enumerated() {
            guard let rank = PaneToolbarView.foldRank(nativeID: item.id) else { continue }
            let raw = items.count + offset
            let slotIndex = reserved.map { raw >= $0 ? raw + 1 : raw } ?? raw
            ranked.append((rank, slotIndex))
        }
        if let reserved { ranked.append((0, reserved)) }
        reservedAt = reserved
        widths = slotWidths
        order = ranked.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index > $1.index }.map(\.index)
    }

    /// Extra trailing-bar width reserved for an absent `changes` button (`0` when present or not a chat row).
    func extraWidth(gap: CGFloat) -> CGFloat {
        reservedAt != nil ? slotWidth + gap : 0
    }

    /// Maps an expanded slot index back to an index in `buttons + nativeButtons` (`nil` for the reserved slot).
    func buttonIndex(forSlot slotIndex: Int) -> Int? {
        guard let reservedAt else { return slotIndex }
        if slotIndex == reservedAt { return nil }
        return slotIndex > reservedAt ? slotIndex - 1 : slotIndex
    }

    /// Maps folded expanded slot indices back to `buttons + nativeButtons` indices.
    func foldedButtonIndices(_ folded: Set<Int>) -> Set<Int> {
        guard reservedAt != nil else { return folded }
        return Set(folded.compactMap(buttonIndex(forSlot:)))
    }
}
