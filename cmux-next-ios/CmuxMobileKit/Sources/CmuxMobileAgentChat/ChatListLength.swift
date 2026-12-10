#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import UIKit

/// What the chat transcript's scroll indicator shows its place in (`devswitch.chat.indicator`).
enum ChatIndicatorMode: String {
    /// cmux draws it (`ListScrollKnob`), at the place in the whole chat, and a finger on it goes
    /// through the whole chat (`ChatTranscriptList.seek(toPlace:)`). The list keeps the turns it
    /// holds and its own length. Selectable (Settings > Internal, the `chat.indicator` switch);
    /// not the default.
    case app
    /// The system's, on a list as long as the whole chat (`ChatListLength`'s room).
    case length
    /// The system's, on the list as long as the turns it holds: the place in those.
    case pages
    /// `app`, with the chat's exact length from the Mac's prompt index (`AgentPromptIndex`) in place
    /// of the estimate, a label for the turn under the finger while it holds the indicator, and a
    /// far place read in deeper pages (`ChatTranscriptList.farReach`). Selectable (Settings >
    /// Internal, the `chat.indicator` switch); not the default.
    case index

    /// The indicator of every build until another is proven no worse in every scenario: the system's,
    /// on the turns the list holds (what the TestFlight build has).
    static let standard: Self = .pages
    /// The indicator is the one cmux draws (`app`, and `index` which also knows the chat's exact length).
    var drawsKnob: Bool { self == .app || self == .index }
    /// The developer switch's name (`DevSwitch.chatIndicator`).
    static let switchName = "chat.indicator"

    /// What was chosen, whatever VoiceOver says: a bench's launch environment
    /// (`CMUX_MOBILE_CHAT_INDICATOR`, DEBUG and Demo builds), the developer switch where a build
    /// has one (other builds remove every stored switch at launch), then cmux INTERNAL's own
    /// choice (Settings > Internal, `InternalSettings.chatIndicator`), then `standard`, in every
    /// build. The classic list (`ChatListEngine`) has the system's on the turns it holds whatever
    /// is chosen.
    static var chosen: Self {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_INDICATOR"].flatMap(Self.init(rawValue:)) { return asked }
        #endif
        if let mode = UserDefaults.standard.string(forKey: DevSwitches.key(switchName)).flatMap(Self.init(rawValue:)) {
            return mode
        }
        return InternalSettings.chatIndicator().flatMap(Self.init(rawValue:)) ?? standard
    }

    /// The mode in use. With VoiceOver on the list keeps its own length and the system's
    /// indicator: VoiceOver reads and adjusts the indicator of the rows it can reach.
    @MainActor static var current: Self {
        UIAccessibility.isVoiceOverRunning ? .pages : chosen
    }
}

/// How long the whole chat is, from the turns its list holds: the Workspaces list's measure
/// (`WorkspacesListLength`), for the chat transcript.
///
/// The transcript holds a window of the chat's turns. The rest are on this phone's disk, before
/// the window and after it (`AgentChatStore.turnsOnDisk`, `newerOnDisk`), or still on the Mac. So
/// the system's scroll indicator on the list as it is shows the place in the window, and moves
/// each time a page comes or goes. With the `chat.indicator` switch at `length` the layout keeps
/// room for the turns it does not hold, before its first row and after its last
/// (`ChatTranscriptLayout.room`): the indicator is at the place in the whole chat, and a finger
/// on it travels the whole chat. The room is the layout's own spacing: no row, no cell, no item
/// in the data source, and no turn in memory.
///
/// With the switch at `app` the same counts and the same measure place the indicator cmux draws
/// (`ChatTranscriptList.placeGeometry`), and the layout keeps no room.
///
/// `turn` is one turn's height for the turns not held: the mean of the turns in the list the
/// first time enough of them have their heights, taken once for a width and a text size
/// (`forget`). A chat's turns differ far more than a list's rows do (a line, or forty screens of
/// tool calls), so a mean taken again with each page would change the room of every turn not
/// held under the finger on the indicator; taken once, the list's length changes at a page's
/// turn only by what that page's turns differ from the mean by.
///
/// The turns on this phone's disk are counted. The turns still on the Mac are not: their number
/// is estimated from the records the Mac has before the oldest one read
/// (`AgentSessionSource.earlierShare`), once, and counted down as pages are read.
@MainActor
final class ChatListLength {
    static let switchName = ChatIndicatorMode.switchName

    /// A turn's height until turns were measured: a prompt and a short answer.
    static let guess: CGFloat = 400
    /// Turns in the list before their mean is taken.
    static let turnsToMeasure = 8
    /// Turns read before the turns still on the Mac are estimated.
    static let turnsToEstimate = 3
    /// A page of turns on disk (`AgentChatStore.makeSpill`): a seek lands within one of the place.
    static let pageTurns = 20

    private(set) var turn: CGFloat = ChatListLength.guess
    private(set) var isMeasured = false
    /// The whole chat's turns as first estimated (those read, and those the Mac still has).
    private(set) var total: Int?
    /// The turns the Mac still has, as last counted (`turnsOnMac`).
    private(set) var onMac = 0

    /// The column width the measure was taken at.
    private var width: CGFloat = 0
    /// The turns read when the whole chat was last estimated.
    private var estimatedAt = 0

    /// Takes the measure from the turns in the list: their rows' `height` over `turns`, at the
    /// column's `width`. Once for a width.
    func measure(height: CGFloat, turns: Int, width: CGFloat) {
        guard !isMeasured || abs(width - self.width) > 0.5, turns >= Self.turnsToMeasure, height > 0, width > 0 else { return }
        turn = max(40, (height / CGFloat(turns)).rounded())
        self.width = width
        isMeasured = true
    }

    /// The text size changed: the turn is measured again from the turns at the new one.
    func forget() { isMeasured = false }

    /// The turns the Mac still has before the oldest read: the first estimate of the whole chat
    /// (`seen` turns read, and `share` times as many not read), less the turns read since. While
    /// the Mac has more than the estimate said, a page's worth.
    ///
    /// The newest turns of a chat need not have as many records as the rest, so the estimate is
    /// taken again each time twice as many turns have been read, but never under a finger
    /// (`held`): the list's length does not change under the indicator being dragged.
    @discardableResult
    func turnsOnMac(seen: Int, share: Double?, more: Bool, held: Bool, exact: Int? = nil) -> Int {
        guard more else {
            total = nil
            onMac = 0
            estimatedAt = 0
            return 0
        }
        // The Mac's prompt index counted them (`ChatIndicatorMode.index`): the chat's length does
        // not change under a finger, nor with each page read, except by the turns the page holds.
        if let exact, exact > 0 {
            total = seen + exact
            estimatedAt = seen
            onMac = exact
            return exact
        }
        // The first estimate is taken from the chat's first turns read (a chat opens on a handful):
        // without one the indicator covers only the turns held, and a drag on it goes nowhere.
        if let share, share.isFinite, share > 0, seen >= Self.turnsToEstimate, total == nil || (!held && seen >= estimatedAt * 2) {
            total = seen + Int((Double(seen) * min(share, 10_000)).rounded())
            estimatedAt = seen
        }
        onMac = total.map { max($0 - seen, Self.pageTurns) } ?? 0
        return onMac
    }

    /// Whether the turns still on the Mac have been estimated.
    var isEstimated: Bool { total != nil }

    /// The room for `older` turns before the rows held and `newer` after them.
    func room(older: Int, newer: Int) -> (before: CGFloat, after: CGFloat) {
        (turn * CGFloat(max(0, older)), turn * CGFloat(max(0, newer)))
    }
}

extension ChatTranscriptList {
    /// The turns the list does not hold are counted with each reload (`placeTurns`), and with
    /// `length` the layout keeps room for them from this reload on: those
    /// on the Mac and on disk before the window and those waiting for their heights above it, and
    /// after it those waiting, those on disk and the newest turns kept in memory past them.
    func keepRoom(turnsInList: Int, waitingAbove: Int, waitingBelow: Int) {
        guard let measure = placeMeasure, source.pagesHistory else { return }
        measure.measure(height: layout.rowsHeight, turns: turnsInList, width: layout.columnWidth)
        let estimated = measure.isEstimated
        let onMac = measure.turnsOnMac(seen: store.turnsSeen, share: store.source.earlierShare, more: store.earlierOnMac,
                                       held: collectionView.isTracking || collectionView.isDragging || knob?.isDragged == true,
                                       exact: exactTurnsOnMac())
        // The chat's length was not known when the indicator was put where it is: the place asked
        // for is gone to again, in the whole chat (`placeApplied`).
        if !estimated, measure.isEstimated, wantedPlace != nil { placeReached = false }
        let pastWindow = store.newerOnDisk > 0 ? store.turns.count - store.shownTurns.count : 0
        placeTurns = (onMac + store.turnsOnDisk + waitingAbove, turnsInList, waitingBelow + store.newerOnDisk + pastWindow)
        // The app's indicator is placed from the counts alone: the list keeps its own length.
        guard length != nil else { return }
        layout.room = measure.room(older: placeTurns.older, newer: placeTurns.newer)
        ChatPerfSignal.gauge("chat.roomBefore", Double(layout.room.before))
        ChatPerfSignal.gauge("chat.roomAfter", Double(layout.room.after))
    }

    /// Screens between the viewport and the rows the list holds toward `direction` (the paged
    /// lists' measure, less the room kept for turns not held): a reader in the room is at the
    /// rows' end, and the next page is asked for.
    func screensToRows(_ direction: PagedListDirection) -> CGFloat {
        let screens = collectionView.pagedScreensToEdge(direction)
        let screen = collectionView.bounds.height
        guard screens.isFinite, screen > 0 else { return screens }
        let room = direction == .up ? layout.room.before : layout.room.after
        return max(0, screens - room / screen)
    }

    /// The screen is over the room, more than a page of turns from the rows held (the scroll
    /// indicator dragged, a long fling): the window becomes the page at that place
    /// (`AgentChatStore.seek`), among the turns on this phone's disk. A place among the turns
    /// still on the Mac, or nearer than a page, is reached by the pages read toward it
    /// (`readAheadIfNear`), the window kept around the reader on the way.
    @discardableResult
    func seekIfOverRoom() -> Bool {
        guard let length, loaded, !reloading, !seekLands, source.pagesHistory, !surface.holdsTranscript, !store.isSeeking,
              !store.isLoadingEarlier, !store.isLoadingNewer, steadyWaitingTurns == 0, steadyWaitingBelow == 0 else { return false }
        let view = collectionView.bounds
        let room = layout.room
        guard view.height > 0, room.before > 0 || room.after > 0 else { return false }
        let top = view.minY + collectionView.adjustedContentInset.top
        let rowsEnd = layout.contentHeight - room.after
        let page = CGFloat(Self.seekPageTurns) * length.turn
        if room.before > 0, view.maxY < room.before - page {
            // Turns before the screen's top, less those on the Mac: the place among the turns held.
            let place = Int(max(0, top) / length.turn) - length.onMac
            guard place >= 0, place < store.turnsOnDisk - Self.seekPageTurns else { return false }
            if store.seek(toHeld: place) {
                seekLands = true
                ChatPerfSignal.count("chat.seeks")
                return true
            }
        } else if room.after > 0, view.minY > rowsEnd + page {
            let into = Int((top - rowsEnd) / length.turn)
            if into < store.newerOnDisk {
                if store.seek(toHeld: store.turnsOnDisk + store.shownTurns.count + into) {
                    seekLands = true
                    ChatPerfSignal.count("chat.seeks")
                    return true
                }
            } else {
                // Past every turn on disk: the newest turns, which never left memory.
                showNewest()
                return true
            }
        }
        return false
    }

    static var seekPageTurns: Int { ChatListLength.pageTurns }

    /// The turns the Mac still has before the oldest this phone holds, counted from its prompt
    /// index (`ChatIndicatorMode.index`); nil in the other modes, before the index is read, and
    /// while the oldest turn's prompt has no seq yet. The index is read once the first screen
    /// is up (`readPromptIndex`).
    func exactTurnsOnMac() -> Int? {
        guard usesIndex, let index = store.source.promptIndex, let seq = store.oldestHeldPromptSeq else { return nil }
        return index.turns(before: seq)
    }

    /// Asks the source for the chat's prompt index, once, as the first screen is up and turns are
    /// still on the Mac; the list counts again when it is in.
    func readPromptIndex() {
        guard usesIndex, loaded, store.earlierOnMac, store.source.promptIndex == nil else { return }
        store.source.loadPromptIndex { [weak self] in
            guard let self, self.loaded, !self.reloading, !self.placePursues else { return }
            self.reload()
        }
    }

    /// Pages one read toward a far place asks the Mac for (`ChatIndicatorMode.index`): a page is
    /// about 20 turns, and the reads toward a far place went one page at a time, each waiting on
    /// the list before the next. The Mac caps a page at 4 MiB. `CMUX_MOBILE_SEEK_REACH` sets it
    /// in DEBUG builds (the bench sweeps it).
    static var seekReach: Int {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_SEEK_REACH"].flatMap(Int.init), asked >= 1 {
            return min(asked, 16)
        }
        #endif
        return 8
    }

    /// The turn the indicator points at while a finger holds it at `place` (0 the chat's first
    /// turn, 1 its newest), from the Mac's index: "Turn 1,277 of 1,980", and the start of its
    /// prompt. Nil before the index is read.
    func captionAt(place: CGFloat) -> (title: String, detail: String)? {
        guard usesIndex, let index = store.source.promptIndex, index.count > 0, let geometry = placeGeometry(), geometry.row > 0 else { return nil }
        let ordinal = Int(geometry.rowAtTop(min(max(place, 0), 1)).rounded(.down))
        guard let entry = index.entry(at: ordinal) else { return nil }
        let number = min(max(ordinal, 0), index.count - 1) + 1
        let line = entry.text.split(whereSeparator: \.isNewline).first.map(String.init) ?? entry.text
        return ("Turn \(number.formatted()) of \(index.count.formatted())", String(line.prefix(80)))
    }

    /// A fling stops at the end of the rows held, as it does on a list as long as its turns: the
    /// pages read ahead of it go in as it comes, and one it outran is waited for there, never in
    /// empty room. Only a finger (on the indicator, or dragging the page) and a jump go into the room.
    func holdFlingAtRows() {
        guard length != nil, collectionView.isDecelerating, !collectionView.isTracking else { return }
        let room = layout.room
        guard room.before > 0 || room.after > 0 else { return }
        let offset = collectionView.contentOffset.y
        let top = room.before - collectionView.adjustedContentInset.top
        let bottom = layout.contentHeight - room.after - collectionView.bounds.height + collectionView.adjustedContentInset.bottom
        if room.before > 0, offset < top - 0.5 {
            UIView.performWithoutAnimation { collectionView.contentOffset.y = top }
        } else if room.after > 0, bottom > top, offset > bottom + 0.5 {
            UIView.performWithoutAnimation { collectionView.contentOffset.y = bottom }
        }
    }
}
#endif
