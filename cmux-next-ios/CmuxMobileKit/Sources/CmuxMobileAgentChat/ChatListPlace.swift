#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import UIKit

/// The chat's scroll indicator drawn by cmux (`ChatIndicatorMode.app`, the Workspaces list's
/// `ListScrollKnob`): where the reader is in the whole chat, and a finger on it goes through the
/// whole chat. The list keeps the turns it holds and its own length.
///
/// The place comes from the counts and the measure `length` mode uses (`ChatListLength`,
/// `keepRoom`): the turns on the Mac and on this phone's disk before the rows held, those after
/// them, and one turn's height for the turns not held. No turn is read or measured for it.
///
/// A place inside the rows held is an offset. A place more than a page of turns from them, among
/// the turns on this phone's disk, is the page there (`AgentChatStore.seek`, the seek `length`
/// mode makes): the rows on screen stay until it is read, and the list opens at the place when it
/// lands. A place among the turns still on the Mac, or nearer than a page, is reached by the
/// pages read toward it from the rows' end, as long as the finger holds the indicator.
extension ChatTranscriptList {
    /// The indicator joins the list, and follows VoiceOver from then on.
    func attachIndicator() {
        guard let knob else { return }
        knob.attach(to: collectionView)
        collectionView.ownIndicator = knob.touchView
        collectionView.placeOwnIndicator = { [weak knob] in knob?.place() }
        collectionView.flashOwnIndicator = { [weak knob] in knob?.flash() ?? false }
        // The chat sets the whole of its indicator's insets by hand (`runVerticalIndicator`, T28:
        // from the bar's bottom edge to the composer's top edge), sides included.
        knob.edges = { list in
            let insets = list.verticalScrollIndicatorInsets
            return (insets.top, insets.left, insets.right)
        }
        knob.geometry = { [weak self] in self?.placeGeometry() }
        // `index`: the turn under the finger is named while it holds the indicator.
        if usesIndex { knob.caption = { [weak self] place in self?.captionAt(place: place) } }
        knob.seek = { [weak self] place in self?.seek(toPlace: place) }
        knob.grabbed = { [weak self] in self?.placeGrabbed?() }
        knob.released = { [weak self] in
            // The list is where it got to; a page on its way still lands at the place asked for.
            guard let self else { return }
            if self.placePursues { self.endPursuit() }
            guard !self.placeSeeks else { return }
            self.wantedPlace = nil
        }
        refreshIndicator()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshIndicator),
                                               name: UIAccessibility.voiceOverStatusDidChangeNotification, object: nil)
    }

    /// With VoiceOver on the system's indicator stays: VoiceOver reads and adjusts that one.
    @objc func refreshIndicator() {
        guard let knob else { return }
        let on = !UIAccessibility.isVoiceOverRunning
        knob.refreshMode(on)
        if collectionView.showsVerticalScrollIndicator == on { collectionView.showsVerticalScrollIndicator = !on }
        if !on, !placeSeeks { wantedPlace = nil }
    }

    /// Where the list is among all the chat's turns; nil while the indicator shows the place in
    /// the turns held (`pages`, a subagent's transcript).
    func placeGeometry() -> ListPlaceGeometry? {
        guard let measure = placeMeasure, source.pagesHistory, collectionView.bounds.height > 0 else { return nil }
        let insets = collectionView.contentInset, indicator = collectionView.verticalScrollIndicatorInsets
        var geometry = ListPlaceGeometry()
        (geometry.before, geometry.held, geometry.after) = (placeTurns.older, max(1, placeTurns.held), placeTurns.newer)
        geometry.rowMeasure = measure.turn
        geometry.content = layout.rowsHeight
        geometry.visible = collectionView.bounds.height - insets.top - insets.bottom
        geometry.track = collectionView.bounds.height - indicator.top - indicator.bottom
        geometry.scrolled = collectionView.contentOffset.y + insets.top - layout.room.before
        return geometry
    }

    /// A finger holds the place asked for: on the indicator, or the bench's on the list.
    private var placeIsHeld: Bool { knob?.isDragged == true || (wantedPlace != nil && collectionView.isTracking) }

    private var placeOffsets: (lowest: CGFloat, highest: CGFloat) {
        let insets = collectionView.contentInset
        let lowest = -insets.top
        return (lowest, max(lowest, layout.contentHeight - collectionView.bounds.height + insets.bottom))
    }

    /// The offset that shows the rows held `scrolled` points from their top, kept inside them.
    private func show(rowsFrom scrolled: CGFloat) {
        let (lowest, highest) = placeOffsets
        let y = min(max(scrolled + lowest + layout.room.before, lowest), highest)
        // A plain offset: no scroll animation, and no end callbacks of one.
        if abs(y - collectionView.contentOffset.y) > 0.25 { UIView.performWithoutAnimation { collectionView.contentOffset.y = y } }
    }

    /// Shows the list at `place` of the whole chat (0 its first turn, 1 its newest): where a
    /// finger put the app's indicator.
    func seek(toPlace asked: CGFloat) {
        guard knob != nil, let measure = placeMeasure, let geometry = placeGeometry(), geometry.scrolls, geometry.row > 0 else { return }
        let place = min(max(asked, 0), 1)
        wantedPlace = place
        placeReached = false
        let turn = geometry.row
        // The top of the screen from the top of the whole chat, and from the top of the rows held.
        let top = place * geometry.range
        if placePursues {
            // The finger moved on: the pages are read toward where it is now.
            pursuedTurns = Int(top / turn)
            return pursuePlace()
        }
        // A reload or a seek's page is on its way: the place is gone to when it is in (`placeApplied`).
        guard loaded, !reloading, !placeSeeks else { return }
        let scrolled = top - turn * CGFloat(geometry.before)
        let page = CGFloat(Self.seekPageTurns) * turn
        if scrolled >= -0.5, scrolled <= max(0, geometry.content - geometry.visible) + 0.5 {
            placeReached = true
            return show(rowsFrom: scrolled)
        }
        if scrolled < 0 {
            // Turns before the screen's top, less those on the Mac: the place among the turns held.
            // A place among the Mac's turns is reached from the oldest turn on this phone.
            let held = max(0, Int(top / turn) - measure.onMac)
            if scrolled < -page, held < store.turnsOnDisk - Self.seekPageTurns {
                switch startSeek(toHeld: held) {
                case .started, .busy: return
                case .refused: break
                }
            }
            // Among the Mac's turns: the pages are read toward the place with the list left as it
            // is (`pursuePlace`), and it opens there once they are read.
            if store.turnsOnDisk == 0, store.earlierOnMac, store.hasEarlierHistory, Int(top / turn) < measure.onMac {
                placePursues = true
                pursuedTurns = Int(top / turn)
                return pursuePlace()
            }
            return show(rowsFrom: 0)
        }
        let into = Int(max(0, scrolled - geometry.content) / turn)
        if scrolled >= geometry.content, endsBeforeNewest, into >= store.newerOnDisk {
            // Past every turn on disk: the newest turns, which never left memory.
            return showNewest()
        }
        if into >= Self.seekPageTurns, into < store.newerOnDisk {
            switch startSeek(toHeld: store.turnsOnDisk + store.shownTurns.count + into) {
            case .started, .busy: return
            case .refused: break
            }
        }
        show(rowsFrom: geometry.content)
    }

    /// The pages before the window are read from the Mac toward the place asked for, while the
    /// finger holds the indicator. The list is not touched on the way (`reload` comes here
    /// instead): put in above rows on screen, each page cost a slow frame, and going to each
    /// one's first row drew a screen of rows several times a frame. The turns the window leaves
    /// behind go to disk. Once the place is among the turns read, the list opens there, as it
    /// does where a seek's page lands.
    func pursuePlace() {
        guard placePursues else { return }
        guard wantedPlace != nil, let measure = placeMeasure, placeIsHeld else { return endPursuit() }
        guard !store.isLoadingEarlier else { return }
        let onMac = measure.turnsOnMac(seen: store.turnsSeen, share: store.source.earlierShare, more: store.earlierOnMac, held: true,
                                       exact: exactTurnsOnMac())
        guard store.earlierOnMac, store.hasEarlierHistory, store.turnsOnDisk == 0,
              pursuedTurns < onMac else { return endPursuit() }
        if store.shownTurns.count > AgentChatStore.windowTrigger, let oldest = store.shownTurns.first?.id {
            store.spillNewer(below: oldest, keeping: AgentChatStore.newerKeep)
        }
        // A far place is read in deeper pages (`index`): the pages still to read, as many as the
        // reach allows. The place is `pursuedTurns` turns from the chat's first, and the oldest turn
        // held is `onMac` turns from it.
        let pagesToRead = max(1, (onMac - pursuedTurns + Self.seekPageTurns - 1) / Self.seekPageTurns)
        store.loadEarlier(reach: usesIndex ? min(Self.seekReach, pagesToRead) : 1)
    }

    /// The place is among the turns read (or the finger let go): the list takes the window as it is now.
    func endPursuit() {
        guard placePursues else { return }
        placePursues = false
        seekLands = true
        placeSeeks = true
        reload()
    }

    private enum SeekStart { case started, busy, refused }

    private func startSeek(toHeld place: Int) -> SeekStart {
        guard source.pagesHistory, !surface.holdsTranscript else { return .refused }
        // Pages on their way go in first: the place is asked for again when they are (`placeApplied`).
        guard !seekLands, !store.isSeeking, !store.isLoadingEarlier, !store.isLoadingNewer,
              steadyWaitingTurns == 0, steadyWaitingBelow == 0 else { return .busy }
        guard store.seek(toHeld: place) else { return .refused }
        seekLands = true
        placeSeeks = true
        ChatPerfSignal.count("chat.seeks")
        return .started
    }

    /// The page of a seek this indicator started is in the list, inside the reload that put it in:
    /// the list opens at the place asked for, before a frame shows the page anywhere else.
    func landPlace() {
        guard placeSeeks else { return }
        placeSeeks = false
        guard let wanted = wantedPlace, let geometry = placeGeometry(), geometry.row > 0 else { return show(rowsFrom: 0) }
        let scrolled = wanted * geometry.range - geometry.row * CGFloat(geometry.before)
        // The page holds the place (pages are whole, and its first turns go in before the rest
        // have their heights): the nearest of its rows is the place, and the rows that follow go
        // in under the reader without moving them. A finger that moved on since is followed.
        let page = CGFloat(Self.seekPageTurns) * geometry.row
        placeReached = scrolled >= -0.5 && scrolled <= geometry.content + page
        show(rowsFrom: scrolled)
    }

    /// The list is where the indicator sent it (the bench waits for this before it reads the place).
    var placeSettled: Bool { !placeSeeks && !placePursues && (wantedPlace == nil || placeReached) }

    /// After a reload: a place the list has not reached yet is gone to with the rows now held,
    /// while a finger holds it there. A place reached is left alone (the reload held the reader's
    /// rows where they were), and without a finger the list is where it got to.
    func placeApplied() {
        guard let wanted = wantedPlace, !placeSeeks else { return }
        guard placeIsHeld else {
            wantedPlace = nil
            return
        }
        if !placeReached { seek(toPlace: wanted) }
    }
}
#endif
