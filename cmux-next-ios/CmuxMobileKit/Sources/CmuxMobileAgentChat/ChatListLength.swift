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

    /// The indicator of every build until another is proven no worse in every scenario: the system's,
    /// on the turns the list holds (what the TestFlight build has).
    static let standard: Self = .pages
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

    /// `chat.roomEdge` at `glide` (`CMUX_MOBILE_CHAT_ROOM_EDGE` says it for one launch): a pull past
    /// the rows held, let go in the room, comes back on a spring (`holdFlingAtRows`).
    static var glidesBack: Bool {
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_ROOM_EDGE"] { return asked == "glide" }
        return DevSwitch.chatRoomEdge.current() == "glide"
        #else
        return false
        #endif
    }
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
    func turnsOnMac(seen: Int, share: Double?, more: Bool, held: Bool) -> Int {
        guard more else {
            total = nil
            onMac = 0
            estimatedAt = 0
            return 0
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
                                       held: collectionView.isTracking || collectionView.isDragging || knob?.isDragged == true)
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
    /// Rows not laid out yet (the open's first layout pass sets the insets before the list is
    /// measured, content height 0) are no distance: infinite, so nothing is read ahead from a
    /// reader who seems at the top of a list that is many screens tall. The list measures again
    /// after the pass (`reload`'s read-ahead, the placement's scroll).
    func screensToRows(_ direction: PagedListDirection) -> CGFloat {
        if collectionView.contentSize.height <= 0, collectionView.numberOfSections > 0,
           collectionView.numberOfItems(inSection: 0) > 0 { return .infinity }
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
                #if DEBUG
                ChatShiftRecorder.cause("seek", readerAsked: true)
                #endif
                return true
            }
        } else if room.after > 0, view.minY > rowsEnd + page {
            let into = Int((top - rowsEnd) / length.turn)
            if into < store.newerOnDisk {
                if store.seek(toHeld: store.turnsOnDisk + store.shownTurns.count + into) {
                    seekLands = true
                    ChatPerfSignal.count("chat.seeks")
                    #if DEBUG
                    ChatShiftRecorder.cause("seek", readerAsked: true)
                    #endif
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

    /// A fling stops at the end of the rows held, as it does on a list as long as its turns: the
    /// pages read ahead of it go in as it comes, and one it outran is waited for there, never in
    /// empty room. Only a finger (on the indicator, or dragging the page) and a jump go into the room.
    ///
    /// A fling that arrives at the rows' end is a frame's travel past it, and is put back before
    /// that frame is drawn. A finger that pulled the page into the room and let go is as far past
    /// as it pulled: put back the same way, the page slid with the finger, showed the empty room
    /// (up to 506 pt of it) and was back where it began one frame after the finger lifted (Aziz's
    /// recording of 2026-12-09 21:42, at 72.7 s). With `chat.roomEdge` at `glide` such a pull comes
    /// back on a spring, as a rubber band lets go (`fingerLetGo`).
    func holdFlingAtRows() {
        guard length != nil, collectionView.isDecelerating, !collectionView.isTracking else { return }
        let offset = collectionView.contentOffset.y
        guard let edge = rowsEdge(past: offset) else { return }
        #if DEBUG
        if collectionView.endingFling { return }
        ChatShiftRecorder.cause(String(format: "flinghold %.0f", Double(edge - offset)))
        if collectionView.letGoInRoom { return glideBack(to: edge) }
        #endif
        UIView.performWithoutAnimation { collectionView.contentOffset.y = edge }
    }

    /// The offset that puts the rows held back at the screen's edge, when `offset` is past them in
    /// the room kept before or after them.
    private func rowsEdge(past offset: CGFloat) -> CGFloat? {
        let room = layout.room
        guard room.before > 0 || room.after > 0 else { return nil }
        let top = room.before - collectionView.adjustedContentInset.top
        let bottom = layout.contentHeight - room.after - collectionView.bounds.height + collectionView.adjustedContentInset.bottom
        if room.before > 0, offset < top - 0.5 { return top }
        if room.after > 0, bottom > top, offset > bottom + 0.5 { return bottom }
        return nil
    }

    #if DEBUG
    /// The finger let go of the page (`scrollViewDidEndDragging`). In the room, with `chat.roomEdge`
    /// at `glide`: the rows come back on a spring, at once when the page stands still, else from the
    /// glide's first step (`holdFlingAtRows`). Without it a page let go at rest stays in the room.
    /// Reduce Motion keeps the step in one frame.
    func fingerLetGo(willDecelerate: Bool) {
        collectionView.letGoInRoom = false
        guard length != nil, ChatListLength.glidesBack, !ChatStreamPace.reducesMotion,
              let edge = rowsEdge(past: collectionView.contentOffset.y) else { return }
        if willDecelerate { collectionView.letGoInRoom = true } else { glideBack(to: edge) }
    }

    /// Called with animations off (a write of the list's own, inside `performWithoutAnimation`), the
    /// rows are back in that frame, as without the switch.
    private func glideBack(to edge: CGFloat) {
        collectionView.letGoInRoom = false
        collectionView.endFling()
        ChatShiftRecorder.cause("glideback")
        UIView.animate(springDuration: 0.4, bounce: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.collectionView.contentOffset.y = edge
        } completion: { [weak self] _ in
            // Where the glide this took the place of would have ended: the list spills and trims as it does then.
            guard let self, !self.collectionView.isTracking, !self.collectionView.isDecelerating else { return }
            self.scrollViewDidEndDecelerating(self.collectionView)
        }
    }
    #endif
}
#endif
