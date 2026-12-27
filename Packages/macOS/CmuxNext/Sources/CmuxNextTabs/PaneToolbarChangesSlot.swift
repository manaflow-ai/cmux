import AppKit
import CmuxNextDesign

/// Reserves the `±` (`changes`) slot in a chat's native top-right toolbar when the chat has no active diff
/// so toggling diff on/off or switching between chats with and without edits never shifts `[≡]` (`inspector`),
/// `[+]`, or the pane's horizontal tabs (Leo 2026-12-27).
@MainActor
enum PaneToolbarChangesSlot {
    /// Expanded slot index in `buttons + nativeButtons` where the reserved `changes` slot sits;
    /// `nil` when `changes` is already present or the bar is not showing a chat's native tool row.
    static func reservedIndex(pinnedCount: Int, nativeItems: [PaneTabRowTool]) -> Int? {
        guard !nativeItems.contains(where: { $0.id == "changes" }),
              nativeItems.contains(where: { $0.id == "chat-menu" }),
              let panelOffset = nativeItems.firstIndex(where: { $0.id == "inspector" || $0.id == "summary" })
        else { return nil }
        return pinnedCount + panelOffset + 1
    }

    static var width: CGFloat { PaneToolbarHeaderGlyph.side }

    /// Extra trailing-bar width reserved for an absent `changes` button (`0` when present or not a chat row).
    static func extraWidth(pinnedCount: Int, nativeItems: [PaneTabRowTool], gap: CGFloat) -> CGFloat {
        reservedIndex(pinnedCount: pinnedCount, nativeItems: nativeItems) != nil ? width + gap : 0
    }

    /// Slot widths and fold order with the reserved `changes` slot inserted at its exact natural position
    /// (folding at rank 0 right after `browser` and `terminal`, before `inspector`).
    static func foldInputs(
        items: [PaneToolbarItem],
        nativeItems: [PaneTabRowTool],
        allButtons: [TitlebarBandButton]
    ) -> (widths: [CGFloat], order: [Int], reservedAt: Int?) {
        var widths = allButtons.map(\.preferredWidth)
        let reservedAt = reservedIndex(pinnedCount: items.count, nativeItems: nativeItems)
        if let reservedAt { widths.insert(width, at: reservedAt) }
        var ranked: [(rank: Int, index: Int)] = []
        for (index, item) in items.enumerated() {
            ranked.append((item.alwaysVisible ? -1 : PaneToolbarView.pinnedFoldRank, index))
        }
        for (offset, item) in nativeItems.enumerated() {
            guard let rank = PaneToolbarView.foldRank(nativeID: item.id) else { continue }
            let raw = items.count + offset
            let slotIndex = reservedAt.map { raw >= $0 ? raw + 1 : raw } ?? raw
            ranked.append((rank, slotIndex))
        }
        if let reservedAt { ranked.append((0, reservedAt)) }
        let order = ranked.sorted { $0.rank != $1.rank ? $0.rank < $1.rank : $0.index > $1.index }.map(\.index)
        return (widths, order, reservedAt)
    }

    /// Maps an expanded slot index back to an index in `buttons + nativeButtons` (`nil` for the reserved slot).
    static func buttonIndex(forSlot slotIndex: Int, reservedAt: Int?) -> Int? {
        guard let reservedAt else { return slotIndex }
        if slotIndex == reservedAt { return nil }
        return slotIndex > reservedAt ? slotIndex - 1 : slotIndex
    }

    /// Maps folded expanded slot indices back to `buttons + nativeButtons` indices.
    static func foldedButtonIndices(_ folded: Set<Int>, reservedAt: Int?) -> Set<Int> {
        guard let reservedAt else { return folded }
        return Set(folded.compactMap { buttonIndex(forSlot: $0, reservedAt: reservedAt) })
    }
}
