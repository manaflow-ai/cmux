import AppKit
#if DEBUG || CMUX_BENCH_HOOKS
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxNextDesign
import CmuxNextDesignTokens

/// The view's changes, from the records path or the page's rows (``AgentPaneMetalRowSource``).
extension AgentPaneMetalSide {
    /// A change of the records path's: drawn until the page's rows draw. Its newest seq counts either way (an injected
    /// record goes after it).
    func takeRecords(_ change: AgentPaneMetalFeed.Change, newest: Int, made: Date?) {
        guard !rows.owns else { newestSeq = newest; return }
        apply(change, newest: newest, made: made)
    }

    func apply(_ change: AgentPaneMetalFeed.Change, newest: Int, made: Date?) {
        // A launch's changes go first, whatever size the half has: a later one edits their rows.
        _ = applyLaunchChanges()
        newestSeq = newest
        switch change {
        case .reset(let items, let images):
            if items.isEmpty { imagesSet = [] }
            view.setItemsKeepingPlace(items)
            awaitingReset = false
            step("reset \(items.count)" + (made.map { " (made \(Int($0.timeIntervalSince(seedTime) * 1000)))" } ?? ""))
            for (id, data) in images where !imagesSet.contains(id) { setImage(data, id) }
            if place != nil { restorePlace() } else if !cover.isHidden { decide(at: nil, how: "end") }
        case .ops(let ops, let kept):
            view.keepingItem(kept, inRowOf: kept.flatMap(firstOfRow)) { for op in ops {
                switch op {
                case .append(let item): view.append([item])
                case .appendText(let bytes): view.appendText(bytes)
                case .replace(let index, let item): view.replaceItem(at: index, with: item)
                case .image(let id, let data): setImage(data, id)
                case .splice(let range, let items): view.splice(range, with: items)
                case .text(let index, let bytes): view.appendText(bytes, toItem: index)
                case .leaves(let index, let change): view.replaceLeaves(ofItem: index, change.range, with: change.text)
                case .ink(let index, let card, let ink): view.setInk(ink, ofItem: index, card: card)
                case .rebuild: break
                }
            } }
            if place != nil { restorePlace() }
        }
    }

    /// Rounds the buttons as the app's are, which the page is told too (`--cmux-button-radius`, `WebTheme.chromeControlVariables`).
    func matchButtons() {
        let corner = Metrics.buttonCornerRadius / max(DesignSettings.shared.uiScale, 0.01)
        guard corner != presenter.buttonCorner else { return }
        presenter.buttonCorner = corner
        view.surface.viewport.relayout()
        view.setNeedsRedraw()
    }

    /// Draws in the colours the page's theme has (``MacPageColors``), its code font and its column. The pane shows the page's own
    /// transcript while the rest of its look is not the one drawn here (``MacPageLook/plain``); the rows go on being taken for when it is.
    func wear(_ colors: [MacPageColors], look: MacPageLook?) {
        if let look {
            if presenter.setLook(look) {
                view.surface.viewport.relayout()
                view.setNeedsRedraw()
            }
            if yields == look.plain {
                yields.toggle()
                step(yields ? "yields" : "draws")
                pane?.needsLayout = true
            }
        }
        guard colors.reduce(false, { presenter.setColors($1) || $0 }) else { return }
        view.refreshPalette()
        cover.match()
    }

    /// The colours of the rows the page laid out itself (``RowFace``).
    func paint(_ paints: [RGBA]) {
        if presenter.setPaints(paints) { view.refreshPalette() }
    }

    /// The first item of the transcript row item `id` is in, as the page has it.
    private func firstOfRow(_ id: String) -> String? {
        let made = rows.drawnRows, items = view.surface.document.items
        guard let row = made[id]?.row, var first = items.firstIndex(where: { $0.id == id }) else { return nil }
        while first > 0, made[items[first - 1].id]?.row == row { first -= 1 }
        return items[first].id
    }

    private func setImage(_ base64: String, _ id: String) {
        guard let data = Data(base64Encoded: base64), let image = NSBitmapImageRep(data: data)?.cgImage.flatMap(TranscriptPixels.init) else { return }
        imagesSet.insert(id)
        view.surface.setImage(image, forItemID: id)
        view.setNeedsRedraw()
    }
}
#endif
