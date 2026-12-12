import AppKit
import QuartzCore

/// A tab that takes another tab's place in a strip (`TabStripModel.successors`: a New Tab key's stand-in, then the
/// daemon's tab of it) keeps that tab's CELL: the same layers under a new id, with their place, their frame and
/// every move in flight. The strip made a new cell at the frame the old one showed and removed the old one, which
/// dropped the old cell's moves: a tab answered while it opened stopped for a frame and opened again on a new
/// curve, and its parts (icon, title) were laid out at rest in a cell still growing. A swap now changes no frame.
@MainActor
enum TabCellHandOver {
    /// Gives `from`'s cell to `item` in `strip`. False when `from` has no cell there (the caller makes one).
    static func hand(_ from: TabID, to item: TabItem, in strip: TabStripView) -> Bool {
        let id = item.id
        guard id != from, strip.cells[id] == nil, let cell = strip.cells[from], let place = strip.placed[from] else { return false }
        (strip.cells[from], strip.cells[id]) = (nil, cell)
        (strip.placed[from], strip.placed[id]) = (nil, place)
        if let end = strip.occlusionEnds.removeValue(forKey: from) { strip.occlusionEnds[id] = end }
        // The cell stays: nothing of it closes, and a tab closing beside it stays pinned to it.
        strip.dying.remove(from)
        strip.goesAt[from] = nil
        strip.closingAnchors[from] = nil
        for (closing, anchor) in strip.closingAnchors where anchor == .some(from) { strip.closingAnchors[closing] = .some(id) }
        // What pointed at the cell by its id points at it still.
        if strip.hoveredID == from { strip.hoveredID = id }
        if strip.closeHoveredID == from { strip.closeHoveredID = id }
        if strip.audioHoveredID == from { strip.audioHoveredID = id }
        if strip.pressedAudioID == from { strip.pressedAudioID = id }
        if strip.pressedCloseID == from { strip.pressedCloseID = id }
        if strip.middlePressID == from { strip.middlePressID = id }
        if strip.lastSelectedID == from { strip.lastSelectedID = id }
        // The tab that stands for a scroll stands on under its new id: the next new tab finds it and takes it off its
        // stand. Left under the old id it had no cell there and stayed standing, over the tab before it (held Cmd-T).
        if let stood = strip.standing, stood.id == from { strip.standing = (id, stood.key) }
        strip.framedCells = nil
        wire(cell, as: id, in: strip)
        cell.update(item: item)
        return true
    }

    /// The actions of `cell`'s accessibility element, which name its tab by id.
    static func wire(_ cell: TabCell, as id: TabID, in strip: TabStripView) {
        cell.accessibility.onPress = { [weak strip] in strip?.model.send(.select(id)) }
        cell.accessibility.onClose = { [weak strip] in strip?.close(id, source: .accessibility) }
        cell.accessibilityToggleAudio = { [weak strip] in strip?.model.send(.toggleAudioMute(id)) }
        cell.accessibilityToggleZoom = { [weak strip] in strip?.model.send(.toggleZoom(id)) }
    }
}
