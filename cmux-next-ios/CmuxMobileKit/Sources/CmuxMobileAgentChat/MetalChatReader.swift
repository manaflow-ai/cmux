// DEBUG and Demo builds only: what the chat screen does by where its reader is, for the Metal transcript's reader.
#if DEBUG && os(iOS)
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
import CmuxMobileDesign
import UIKit

/// The UIKit list is hidden while Metal draws the chat, and rests at the newest turn whatever the reader does. What the screen
/// takes from that list's scroll (earlier turns read ahead, Jump to bottom, a sent prompt brought into view, the chat read)
/// is taken from here instead.
extension MetalChatTranscript {
    /// Within this of its end a reader is at the newest turn, as the UIKit list's is.
    private static let nearEnd = 80.0

    /// The reader's place for Jump to bottom's rule: where they are, and where the chat ends (`beyond` under the last turn
    /// held while newer ones wait).
    func place(beyond: CGFloat) -> (offset: CGFloat, end: CGFloat) {
        let viewport = view.surface.viewport, end = CGFloat(viewport.maxOffset)
        return (viewport.isEndBound ? end : CGFloat(viewport.offset), end + (viewport.goesOn ? beyond : 0))
    }

    /// Each frame drawn, and each time the turns change under the reader.
    func readerMoved() {
        // Drawn inside SwiftUI's graph update (a layout pass): told once it has ended.
        guard !ChatGraphUpdate.isRunning else {
            ChatGraphUpdate.afterUpdate { [weak self] in self?.readerMoved() }
            return
        }
        let viewport = view.surface.viewport
        let atNewest = viewport.isEndBound || !viewport.goesOn && viewport.maxOffset - viewport.offset <= Self.nearEnd
        if surface.metalAtNewest != atNewest { surface.metalAtNewest = atNewest }
        if view.scrollView.isTracking { restsAtTop = false }
        onReader?()
        readAhead()
        readMissingSteps()
    }

    /// An opened fold's loading row asks for the steps it stands for as it comes into view, and again once a read moved
    /// their edge, as the UIKit row does (`MissingStepsRow`).
    private func readMissingSteps() {
        let document = view.surface.document, shown = view.surface.lastVisible
        // No frame shows the turns as they are now.
        guard !shown.isEmpty else { return }
        var inView: [String: MissingSteps] = [:]
        for place in shown {
            guard case .row(let row)? = targets[document.items[Int(document.blocks[place.index].item)].id],
                  case .missingSteps(let missing) = row.kind else { continue }
            inView[row.turnID] = missing
        }
        let turns = inView.filter { asked[$0.key] != $0.value }.keys
        asked = inView
        guard !turns.isEmpty else { return }
        // Not in the frame being drawn, as `readAhead`.
        Task { @MainActor [store] in turns.forEach(store.loadMissingSteps) }
    }

    /// The turns past either end of those held, asked for well before the reader gets there (`ChatTranscriptList.readAheadIfNear`).
    private func readAhead() {
        guard !asksAhead, nearsEarlier || nearsNewer else { return }
        asksAhead = true
        // Not in the frame being drawn: the turns may be half set.
        Task { @MainActor [weak self] in
            guard let self else { return }
            asksAhead = false
            if nearsNewer { store.loadNewer() }
            if nearsEarlier { store.readAhead(screensAbove: screens(view.surface.viewport.offset)) }
        }
    }

    private var nearsEarlier: Bool {
        store.hasEarlierHistory && !store.isLoadingEarlier && !surface.holdsTranscript && !restsAtTop
            && screens(view.surface.viewport.offset) < AgentChatStore.readAheadScreens
    }

    private var nearsNewer: Bool {
        let viewport = view.surface.viewport
        return store.hasNewerHistory && !store.isLoadingNewer && !surface.holdsTranscript
            && screens(viewport.maxOffset - viewport.offset) < AgentChatStore.readAheadScreens
    }

    /// `points` in screens; endless before the view has a height.
    private func screens(_ points: Double) -> Double {
        let height = view.surface.viewport.height
        return height > 0 ? points / height : .infinity
    }

    /// Jump to bottom, Jump to top and a sent prompt. To the top of the turns held: earlier ones wait for the reader's own
    /// scroll, as in the UIKit list.
    func jump(toTop: Bool, animated: Bool) {
        view.scrollView.haltScrollMomentum()
        restsAtTop = toTop
        if !toTop, store.hasNewerHistory {
            store.collapseToNewest()
            reload()
        }
        view.jump(toTop: toTop, still: !animated || UIAccessibility.isReduceMotionEnabled)
    }
}
#endif
