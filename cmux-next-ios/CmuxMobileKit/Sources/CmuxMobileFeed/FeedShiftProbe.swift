// DEBUG only: the Feed's frame-shift measure for FEED-15 (FeedArrivalShiftUITests).
#if DEBUG && os(iOS)
import CmuxMobileDesign
import CoreFoundation
import OSLog
import QuartzCore
import UIKit

/// Measures whether rows arriving while the Feed is read move the row being read
/// (`CMUX_MOBILE_FEED_SHIFT_PROBE=1`). Every display frame it reads the read row (the first event
/// row whose top is on screen) and where it is on screen, and compares the move with what the
/// scroll explains: the finger's own travel while dragging (the pan's translation, not the offset,
/// so a correction the drag undoes is not taken for the person's scroll), the offset's move while
/// decelerating or jumping, less every offset the list sets itself (`correcting`: the anchor
/// restore, the header's compensation). A row that moves more than that moved for another reason:
/// the shift (acceptance SB: at most 0.5 pt in every frame, `shiftedFrames` 0). Frames that start at
/// the very top are not judged (new rows show there, FEED-15), nor at the bottom edge (the rubber
/// band); a frame that reaches the top from below it is.
///
/// At rest (no finger, no deceleration) the scroll explains no move: the row's on-screen move is the
/// shift. The table's own offset moves are never the scroll's: with estimated row heights
/// (feat-cmux-next, 140 pt) UIKit swaps a row's estimate for its height above the screen and moves
/// the offset by the same amount in its layout pass, so nothing on screen moves (land-47342 green
/// 3e646d74: about 250 of 270 shifted frames were these, the row still on screen). An offset move
/// inside the table's layout (`tableLayout`) that comes with a content height change is the table's.
///
/// A frame under a finger (one down at both of its ticks, no deceleration it caught) is judged on screen
/// alone (``FeedShiftFinger``): the read row's on-screen move against the finger's own travel over the
/// frame, the pan's translation at this tick less at the last one. No offset is remembered, so a move
/// UIKit makes with the content goes unseen, as on screen: 12158532 (RestAfterFling) had three drags
/// whose pan began after the table moved the offset and the content height together by 146-154 pt with
/// no scroll callback, the read row still; counted from the offset at the last callback, the pan's
/// first move read 146-154 pt against the finger's 13.3 and the row's 13.3 pt move with the finger read
/// as a shift. The pan's translation counts only once the pan has changed (`.changed`): until it begins
/// UIKit keeps the last gesture's in it (-159 at rest there), and a new drag's travel starts from zero
/// (green-43: 3 frames of 290 pt in Drag, the previous drag's 300 pt less the slop). While it is
/// `.began` the translation holds the finger's travel past the slop but UIKit has not moved the offset by
/// it: it zeroes it, or moves the offset by all of it at the first `.changed` (71f0642d, every drag start:
/// "+11.3 then -11.3", or "+7.3, then 20.7 for 13.3", the row still on screen in the `.began` frame). So a
/// `.began` frame is a still finger, and the first `.changed` one's travel is its translation from zero.
/// A correction set while the finger rests, or undone as the pan begins, moves the row on screen past the
/// finger: a shift.
/// The deceleration, and the frames a finger lifts in or catches a deceleration in, are judged by the
/// scroll's callbacks as below: UIKit's deceleration shows only as the offset, with no finger to read.
/// A decelerating callback is the scroll's only when UIKit's deceleration step set the offset
/// (``isDecelerationStep(_:)``: the setter's caller is `_smoothScrollSyncWithUpdateTime:`, not the
/// list's code); any other set while it decelerates (the list's, or UIKit's for a content change) is
/// not, so a set that moves the rows on screen mid-fling shows as a shift instead of passing as scroll.
///
/// A deceleration that undoes the list's correction reads as the scroll's own move, so the shift
/// would cancel out: ``FeedDecelerationJudge`` judges each decelerating frame against the deceleration
/// (a move back, a drop below half its speed, a move off its speed once the list looks still), but only
/// after something other than UIKit's step moved the list (the list acted, a set that is not the step, a
/// content height change), and with each move timed by UIKit's steps; such a jump counts as a shifted
/// frame of its own. Every judged decelerating frame's velocity is logged (category `feed-shift`), so such
/// a frame shows in the app log's timeline. A stall (a held main thread) is judged with the frame after it
/// (``FeedDecelerationJudge``). The read row is judged in every frame as before. A stall counts as
/// `stalls=`, its length in the notes (a21175ed's Fling pressure84: three tail frames of 2.1 to 4.2 pt
/// "against" with the row unmoved and nothing set; under 60 pt/s a frame needs 53 ms or more for that).
///
/// `rest=` counts the shifted frames in which the list looked still: no finger travel, or a
/// deceleration under `stillSpeed` (a point a frame), or no motion at all. That is the jump in
/// Aziz's recording (109.59 s: the pill went 102 -> 103 and every row moved down one row, the list
/// still). The reading ends with the last notes (` | ` then one per shifted frame and per offset the
/// list set while UIKit moved it), so a failure says when and how.
///
/// A test may name the row to judge (`CMUX_MOBILE_FEED_SHIFT_WATCH=feed.row.<id>`): then that row is
/// judged instead of the top-most one, and a row below a resized row moving (SH-11 rule b) is not
/// counted. The rows above it are reported too
/// (`above=…`: the most any visible row above it moved), so a test of rule (b) checks both.
///
/// With the probe on, the rig's load waits for the test's signal: a Darwin notification
/// (`FeedShiftProbe.startSignal`, on CFNotificationCenter's Darwin center) the UI test posts once it has placed the list. XCUITest waits for
/// the app to go idle before each action, and a running load never lets it, so placing the list
/// under load took 40-118 s (feed15-red-2 c4876285); a timer could not know when placing ends. The
/// measure starts with the load. `CMUX_MOBILE_FEED_STRESS_HEADER=S`
/// shows and clears the Feed's refresh error every S seconds once the load starts: the header
/// changes height away from the top. `CMUX_MOBILE_FEED_SHIFT_PLACE=PT` places the list PT points
/// below its true top when the signal comes (a drag that short read as a hold on a row and opened
/// it: green-43 and feed15-red-7, RestJustBelowTop, "No matches found for Table").
/// `CMUX_MOBILE_FEED_SHIFT_ARRIVE=tail,touch` has the rig add one new row on top at the moment the
/// case is about (`onArrive`): `tail`, once per deceleration, when it slows under `stillSpeed` (the
/// list looks at rest while UIKit still moves it); `touch`, once per touch, a moment after a finger
/// comes down, while it has moved under 20 pt (a finger resting, then creeping). The reading is the
/// table's accessibility label:
/// `shift samples=… shifted=… max=… arrivals=… against=… above=… rest=… arrived=… stalls=… | notes`.
@MainActor
final class FeedShiftProbe {
    static let shared = FeedShiftProbe()

    static let enabled = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHIFT_PROBE"] == "1"
    /// The Darwin notification that starts the load and the measure (posted by the UI test).
    static let startSignal = "dev.cmux.mobile.feed-shift.start"
    /// What waits for the signal (the rig's live timer), run when it comes.
    private var onStart: [() -> Void] = []
    private var started = false
    static let headerEvery: TimeInterval? = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_STRESS_HEADER"].flatMap(Double.init)
    /// Where the list is placed when the signal comes, in points below its true top.
    static let placeBelowTop: CGFloat? = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHIFT_PLACE"]
        .flatMap(Double.init).map { CGFloat($0) }
    /// The moments the rig adds a row at (`tail`, `touch`).
    static let arriveOn = Set((ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHIFT_ARRIVE"] ?? "")
        .split(separator: ",").map(String.init))
    /// The stalls named in the notes (the rest are counted).
    static let stallNoteCap = 8
    /// The rig's one new row on top (FeedStressRig).
    var onArrive: (() -> Void)?

    private weak var table: UIScrollView?
    /// The list's event rows (fold lines left out), and each one's top in the list's content: from the list's
    /// row geometry where it has one, never by reading cells mid-update.
    private var rowTops: () -> [(String, CGFloat)] = { [] }
    /// How many rows the list holds (arrivals are counted by its growth).
    private var rowCount: () -> Int = { 0 }
    private var token: FrameClock.Token?
    private var measuring = false
    private var isCorrecting = false
    private var lastOffset: CGFloat = 0
    private var lastTranslation: CGFloat?
    /// The pan's translation at the last frame (a still finger: under half a point since).
    private var lastFrameTranslation: CGFloat?
    /// The way the last drag moved the offset (+1, -1): a deceleration after it goes the same way.
    private var dragDirection: CGFloat = 0
    /// The finger's travel between frame ticks (frames under a finger are judged on screen).
    private var finger = FeedShiftFinger()
    /// The offset's move since the last frame that the scroll explains.
    private var explained: CGFloat = 0
    private var last: (id: String, screenY: CGFloat)?
    private var lastRows = 0
    /// The row a test named (`CMUX_MOBILE_FEED_SHIFT_WATCH`), else the top-most visible row.
    private var watched: String? = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHIFT_WATCH"]
    /// The visible rows above the watched one, where they were on screen last frame.
    private var lastAbove: [String: CGFloat] = [:]
    private(set) var maxAbove: CGFloat = 0
    /// The deceleration's judge: UIKit's moves while decelerating, judged against the deceleration.
    private var deceleration = FeedDecelerationJudge()
    /// This deceleration's tail arrival was asked for; this touch's was.
    private var tailArrived = false
    private var touchDown: CFTimeInterval?
    private var touchArrived = false
    private(set) var againstFrames = 0
    /// Decelerating frames the main thread held (``FeedDecelerationJudge/stallFrames``), and the list's
    /// own correction during the frame (then a long frame is not a stall).
    private(set) var stalls = 0
    private var correctedThisFrame = false
    /// The display's interval (`FrameClock.Tick.nominal`) at the last frame.
    private var nominal: CFTimeInterval = 1.0 / 60
    private let log = Logger(subsystem: "dev.cmux.mobile", category: "feed-shift")
    private(set) var samples = 0
    private(set) var shiftedFrames = 0
    private(set) var restFrames = 0
    private(set) var maxShift: CGFloat = 0
    private(set) var arrivals = 0
    private(set) var arrived = 0
    private var notes: [String] = []
    private var startedAt: CFTimeInterval = 0
    private var headerTimer: Timer?
    /// The table lays out (`FeedCollectionView.layoutSubviews`): an offset move with a content height
    /// change in it is an estimate swap, not the scroll.
    private var inTableLayout = false
    private var lastContentHeight: CGFloat = 0
    /// This frame's offset moves that no scroll made (the table's own, or at rest), and the list's actions.
    private var unexplained: CGFloat = 0
    private var frameOffset: CGFloat = 0
    private var frameContentHeight: CGFloat = 0
    private var actions: [String] = []
    /// The last frame started at the true top; when the last frame was.
    private var lastAtTop = false
    private var lastFrameAt: CFTimeInterval = 0

    /// The Feed's table: its event rows from its own row geometry (never its cells: reading them ends what a
    /// table update left pending, in the frame callback instead of the layout pass).
    func attach(_ table: UITableView) {
        attach(table, rowCount: { [weak table] in
            guard let table, table.numberOfSections > 1 else { return 0 }
            return table.numberOfRows(inSection: 1)
        }, rowTops: { [weak table] in
            guard let table else { return [] }
            let source = table.dataSource as? FeedTableDataSource
            return (table.indexPathsForVisibleRows ?? []).compactMap { path -> (String, CGFloat)? in
                guard path.section == 1, let id = source?.itemIdentifier(for: path) else { return nil }
                return (id, table.rectForRow(at: path).minY)
            }
        })
    }

    /// The Feed's list (its PagedList collection view, or the table): the measure starts when the test's
    /// signal comes. `rowTops`: the event rows on screen, each one's id and top in the list's content.
    func attach(_ table: UIScrollView, rowCount: @escaping () -> Int, rowTops: @escaping () -> [(String, CGFloat)]) {
        guard Self.enabled, self.table == nil else { return }
        self.table = table
        self.rowCount = rowCount
        self.rowTops = rowTops
        lastOffset = table.contentOffset.y
        // A Darwin notification, which a UI test can post across processes. The callback may come
        // on any thread; it hops to the main actor. The probe is a process-long singleton, so the
        // unretained pointer outlives the observer.
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), Unmanaged.passUnretained(self).toOpaque(),
                                        { _, observer, _, _, _ in
                                            guard let observer else { return }
                                            let pointer = UInt(bitPattern: observer)
                                            DispatchQueue.main.async {
                                                MainActor.assumeIsolated {
                                                    guard let raw = UnsafeRawPointer(bitPattern: pointer) else { return }
                                                    Unmanaged<FeedShiftProbe>.fromOpaque(raw).takeUnretainedValue().start()
                                                }
                                            }
                                        },
                                        Self.startSignal as CFString, nil, .deliverImmediately)
    }

    /// Runs `body` when the test's signal comes (at once if it came already).
    func whenStarted(_ body: @escaping () -> Void) {
        if started { body() } else { onStart.append(body) }
    }

    private func start() {
        guard let table, !started else { return }
        started = true
        if let below = Self.placeBelowTop {
            table.setContentOffset(CGPoint(x: 0, y: -table.adjustedContentInset.top + below), animated: false)
        }
        for body in onStart { body() }
        onStart = []
        measuring = true
        startedAt = CACurrentMediaTime()
        lastRows = rows(table)
        lastOffset = table.contentOffset.y
        lastContentHeight = table.contentSize.height
        frameOffset = table.contentOffset.y
        frameContentHeight = table.contentSize.height
        token = FrameClock.shared.subscribe { [weak self] tick in
            if tick.nominal > 0 { self?.nominal = tick.nominal }
            self?.frame(at: tick.timestamp)
        }
        if let every = Self.headerEvery {
            let timer = Timer(timeInterval: every, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.toggleHeader() }
            }
            RunLoop.main.add(timer, forMode: .common)
            headerTimer = timer
        }
        publish()
    }

    /// The header's refresh error shows and clears in turn (`CMUX_MOBILE_FEED_STRESS_HEADER`).
    private var headerShown = false
    private func toggleHeader() {
        headerShown.toggle()
        if headerShown { FeedStore.shared.setRefreshErrorForDemo() } else { FeedStore.shared.clearRefreshErrorForDemo() }
    }

    /// The list's own correction of the offset (keeping the read row in place): not the scroll.
    func correcting(_ body: () -> Void) {
        let before = table?.contentOffset.y ?? 0
        isCorrecting = true
        body()
        isCorrecting = false
        guard let table else { return }
        lastOffset = table.contentOffset.y
        if abs(table.contentOffset.y - before) > 0.25 { correctedThisFrame = true }
        // Set while UIKit moves the offset itself: the gesture or the deceleration may undo it.
        if measuring, table.isTracking || table.isDecelerating {
            note(String(format: "set %+.1f while %@", table.contentOffset.y - before,
                        table.isTracking ? "tracking (pan \(table.panGestureRecognizer.state.rawValue))" : "decelerating"))
        }
    }

    /// PagedList moved the offset by `delta` for a reason that is not the scroll (`PagedListProbe.offsetCorrected`:
    /// its corrections, UIKit's moves inside an update or a layout pass, a bounds-only set no `contentOffset`
    /// notification shows). Told before the notification of the set it is part of: the offset last seen moves
    /// with it, so the next notification's move is the scroll's alone, as `correcting` did for the table.
    func offsetCorrected(_ delta: CGFloat) {
        guard measuring, !isCorrecting else { return }
        correctionsReported = true
        lastOffset += delta
        if abs(delta) > 0.25 { correctedThisFrame = true }
        libraryCorrected += delta
        // The big ones are kept with who made them (I8-10: the 455 pt move mid-fling).
        if abs(delta) > 120, let table {
            let state = table.isTracking ? "tracking" : table.isDecelerating ? "decel" : "rest"
            capture("corrected", String(format: "corrected %+.1f to %.1f %@", delta, table.contentOffset.y, state))
        }
    }

    /// PagedList's frame-shift measure after each of its layout passes (`PagedListProbe.frameShift`).
    func libraryShift(_ shift: CGFloat) {
        guard measuring else { return }
        librarySamples += 1
        if abs(shift) > 0.5 { libraryShifted += 1 }
        libraryMaxShift = max(libraryMaxShift, abs(shift))
    }
    private(set) var libraryCorrected: CGFloat = 0
    /// PagedList reports its own offset moves (``offsetCorrected(_:)``): a deceleration step that undoes one shows
    /// as the read row's own move, so a frame flagged against the deceleration is judged on that row
    /// (``FeedDecelerationJudge/Verdict/seenAgainst(rowScroll:)``).
    private(set) var correctionsReported = false
    private(set) var librarySamples = 0
    private(set) var libraryShifted = 0
    private(set) var libraryMaxShift: CGFloat = 0

    /// The table's layout pass (`FeedCollectionView.layoutSubviews`).
    func tableLayout(_ body: () -> Void) {
        let was = inTableLayout
        inTableLayout = true
        body()
        inTableLayout = was
    }

    /// What the list did (an apply, a header re-measure, a resize): a shifted frame names the ones since the last frame.
    func did(_ action: @autoclosure () -> String) {
        guard measuring else { return }
        actions.append(action())
        if actions.count > 6 { actions.removeFirst(actions.count - 6) }
    }

    /// The offset moved (`scrollViewDidScroll`).
    func scrolled(_ scrollView: UIScrollView) {
        guard measuring else { return }
        let offset = scrollView.contentOffset.y
        let height = scrollView.contentSize.height
        defer {
            lastOffset = offset
            lastContentHeight = height
        }
        if isCorrecting { return }
        let move = offset - lastOffset
        // An estimate swap: the table moved the offset with its content, in its own layout pass.
        if inTableLayout, abs(height - lastContentHeight) > 0.25 {
            unexplained += move
            return
        }
        if scrollView.isTracking {
            // The finger's travel since the last callback (since the pan began, on its first move): the
            // content follows it, so the offset goes the other way. Never the offset's own move, which
            // may hold a move UIKit made with the content since the last callback (12158532).
            let pan = scrollView.panGestureRecognizer
            let translation = FeedShiftFinger.translation(tracking: true, panState: pan.state, translation: pan.translation(in: scrollView).y)
            let part = -((translation ?? 0) - (lastTranslation ?? 0))
            explained += part
            lastTranslation = translation
            if abs(part) > 0.5 { dragDirection = part > 0 ? 1 : -1 }
        } else if scrollView.isDecelerating {
            lastTranslation = nil
            // Deceleration, the rubber band: UIKit's own motion, only when its deceleration step set the
            // offset (the list's own corrections are not here: `correcting` took them out already). Any
            // other set while it decelerates is not the scroll's: judged on screen like a set at rest.
            let step = decelerationStepSetThis()
            let credit = Self.decelerationCredit(move: move, step: step)
            explained += credit.explained
            if step { deceleration.step(move, at: CACurrentMediaTime()) }
            // A step far past a fling's frame (the list's correction for rows above, folded into the step's
            // set) is kept with who made it, so a shifted frame names it.
            if step, abs(move) > 120 {
                capture("decel-step-big", String(format: "decel step %+.1f to %.1f%@", move, offset, inTableLayout ? " in layout" : ""))
            }
            unexplained += credit.unexplained
            // Who set it: kept like a set at rest (runE 194.86's layout pass, unnamed in that run).
            if !step, abs(move) > 0.5 {
                capture(inTableLayout ? "decel-set-layout" : "decel-set",
                        String(format: "decel set %+.1f to %.1f%@", move, offset, inTableLayout ? " in layout" : ""))
            }
        } else {
            // At rest no scroll moves the list: what moves on screen moved for another reason.
            lastTranslation = nil
            unexplained += move
        }
    }

    private func rows(_ table: UIScrollView) -> Int { rowCount() }

    private func frame(at now: CFTimeInterval) {
        guard let table else { return }
        if !table.isTracking {
            // No finger: the next drag's translation starts from zero.
            lastTranslation = nil
            touchDown = nil
            touchArrived = false
        }
        askForTouchArrival(table, at: now)
        let pan = table.panGestureRecognizer
        let fingerTravel = finger.tick(tracking: table.isTracking, decelerating: table.isDecelerating,
                                       translation: FeedShiftFinger.translation(tracking: table.isTracking, panState: pan.state,
                                                                                translation: pan.translation(in: table).y))
        // The scroll's move on screen this frame: the finger's travel under a finger, else the negative of
        // the offset move the scroll's callbacks explain.
        let scrollOnScreen = fingerTravel ?? -explained
        let still = looksStill(table)
        let verdict = checkDeceleration(table, at: now)
        var againstShift = verdict.stall == nil ? verdict.against ?? 0 : 0
        let count = rows(table)
        if count > lastRows { arrivals += count - lastRows }
        lastRows = count
        let top = table.contentOffset.y + table.adjustedContentInset.top
        let maxOffset = table.contentSize.height - table.bounds.height + table.adjustedContentInset.bottom
        // At the very top new rows show there (FEED-15): a frame that starts at the top is not judged.
        // A frame that ends there from below it is (aee7db2c RestJustBelowTop: the list 12 pt below the
        // top was put at the top by an arrival, every row moved down a row, and no frame was judged).
        // The bottom edge's rubber band is not judged.
        let atTop = top <= 0.5
        let atEdge = (atTop && lastAtTop) || table.contentOffset.y >= maxOffset - 0.5
        defer { lastAtTop = atTop }
        let visibleTop = table.contentOffset.y + table.adjustedContentInset.top
        // The event rows on screen, from the table's row geometry, never its cells: reading the cells
        // ends what a table update left pending, here, in the frame callback, instead of in the layout
        // pass, so the probe would move what it measures (the list keeps its reader in that pass).
        let cells = rowTops().map { ("feed.row.\($0.0)", $0.1) }
        // The rows that can be read, by the list's rule (FeedListController.readerRow): those whose top is on
        // screen, between the bars; with none (one row fills the screen), the row the top edge cuts.
        let visibleBottom = table.contentOffset.y + table.bounds.height - table.adjustedContentInset.bottom
        let topsOnScreen = cells.filter { $0.1 >= visibleTop - 0.5 && $0.1 < visibleBottom - 0.5 }
        let rows = topsOnScreen.isEmpty ? cells.filter { $0.1 < visibleTop - 0.5 }.max { $0.1 < $1.1 }.map { [$0] } ?? [] : topsOnScreen
        let named = watched.flatMap { name in rows.first { $0.0 == name } }
        // The row read last frame, followed by its id while the table shows it (its top may have moved
        // above the screen); else the top-most row whose top is on screen.
        let followed = last.flatMap { was in cells.first { $0.0 == was.id } }
        let read = named ?? followed ?? rows.min { $0.1 < $1.1 }
        // The rows above the read row: none of them may move either (SH-11).
        if let read, !atEdge {
            var above: [String: CGFloat] = [:]
            for row in rows where row.1 < read.1 { above[row.0] = row.1 - table.contentOffset.y }
            for (id, y) in above { if let was = lastAbove[id] { maxAbove = max(maxAbove, abs((y - was) - scrollOnScreen)) } }
            lastAbove = above
        } else {
            lastAbove = [:]
        }
        let wasUnexplained = unexplained
        let offsetMove = table.contentOffset.y - frameOffset
        let heightMove = table.contentSize.height - frameContentHeight
        let wasActions = actions
        let previousFrame = lastFrameAt
        lastFrameAt = now
        // The next frame follows the top-most row whose top is on screen.
        let next = named ?? rows.min { $0.1 < $1.1 }
        defer {
            explained = 0
            unexplained = 0
            actions = []
            frameOffset = table.contentOffset.y
            frameContentHeight = table.contentSize.height
            last = next.map { (id: $0.0, screenY: $0.1 - table.contentOffset.y) }
        }
        guard let read, let last, last.id == read.0, !atEdge else { return }
        let screenY = read.1 - table.contentOffset.y
        // Judged on what the reader saw once PagedList reports its own moves (I8-10): the row's move on screen.
        if againstShift > 0, correctionsReported {
            againstShift = verdict.seenAgainst(rowScroll: -(screenY - last.screenY)) ?? 0
        }
        if againstShift > 0 { againstFrames += 1 }
        // The row's on-screen move, against the scroll's.
        let rowShift = FeedShiftFinger.shift(screenMove: screenY - last.screenY, scrollOnScreen: scrollOnScreen)
        let shift = max(rowShift, againstShift)
        samples += 1
        if shift > 0.5 {
            shiftedFrames += 1
            if still { restFrames += 1 }
            let state = table.isTracking ? "drag" : table.isDecelerating ? "decel" : "rest"
            // The frame's length: a long frame (the main thread held) in which the deceleration lost
            // its motion reads as a decel move against its speed, with no row moved.
            let line = String(format: "shift %.1f (row %.1f, decel %.1f) %@%@ frame %.0f ms screen %+.1f scroll %+.1f%@ offset %+.1f (not scroll %+.1f) size %+.1f %@ [%@]",
                              shift, rowShift, againstShift, state, still ? " still" : "", (now - previousFrame) * 1000, screenY - last.screenY, -scrollOnScreen,
                              fingerTravel == nil ? "" : " (finger)", offsetMove, wasUnexplained, heightMove, String(read.0.dropFirst("feed.row.".count)),
                              wasActions.joined(separator: ", "))
            note(line)
            keepStacks(forShiftAt: now, since: previousFrame, note: line)
        }
        if shift > maxShift { maxShift = shift }
        if samples % 10 == 0 || shift > 0.5 { publish() }
    }

    /// The list looks still this frame: a finger that has not moved half a point, a deceleration
    /// under `stillSpeed`, or no motion at all.
    private func looksStill(_ table: UIScrollView) -> Bool {
        if table.isTracking {
            let translation = table.panGestureRecognizer.translation(in: table).y
            defer { lastFrameTranslation = translation }
            return abs(translation - (lastFrameTranslation ?? translation)) < 0.5
        }
        lastFrameTranslation = nil
        if table.isDecelerating { return deceleration.calm }
        return true
    }

    /// `touch`: once per touch, while the finger is down and has moved under 20 pt (resting before its
    /// pan begins, or creeping as it begins).
    private func askForTouchArrival(_ table: UIScrollView, at now: CFTimeInterval) {
        guard Self.arriveOn.contains("touch"), table.isTracking, !touchArrived,
              abs(table.panGestureRecognizer.translation(in: table).y) < 20 else { return }
        if touchDown == nil { touchDown = now }
        guard let down = touchDown, now - down >= 0.05 else { return }
        touchArrived = true
        arrive("touch")
    }

    private func arrive(_ moment: String) {
        guard let onArrive else { return }
        arrived += 1
        note("arrive (\(moment))")
        onArrive()
    }

    /// A decelerating frame's move against the deceleration (``FeedDecelerationJudge``), else 0. Logs
    /// each decelerating frame's velocity, and notes a stall.
    private func checkDeceleration(_ table: UIScrollView, at now: CFTimeInterval) -> FeedDecelerationJudge.Verdict {
        defer { correctedThisFrame = false }
        let decelerating = table.isDecelerating && !table.isTracking
        if !decelerating { tailArrived = false }
        // Something other than UIKit's step moved the list this frame: the list acted, an offset set that is
        // not the step (`unexplained`), or a content height change.
        let listActed = !actions.isEmpty || correctedThisFrame
        let moved = listActed || abs(unexplained) > 0.5 || abs(table.contentSize.height - frameContentHeight) > 0.5
        let verdict = deceleration.frame(at: now, previousFrame: lastFrameAt, nominal: nominal, decelerating: decelerating,
                                         listActed: listActed, moved: moved, dragDirection: dragDirection)
        if let length = verdict.stall {
            stalls += 1
            if stalls <= Self.stallNoteCap {
                // What the frame alone read as before stalls were told apart, so a run shows both.
                note(String(format: "stall %.0f ms (decel move %+.1f, at %.0f pt/s; alone it read %@)", length * 1000, verdict.move,
                            verdict.previousVelocity ?? 0, verdict.alone.map { String(format: "%.1f pt against", $0) } ?? "no jump"))
            }
            return verdict
        }
        if let v = verdict.velocity {
            log.notice("FEEDSHIFT decel t=\(now, format: .fixed(precision: 3)) move=\(Double(verdict.move), format: .fixed(precision: 2)) v=\(Double(v), format: .fixed(precision: 1)) prev_v=\(Double(verdict.previousVelocity ?? 0), format: .fixed(precision: 1))\((verdict.against ?? 0) > 0 ? " AGAINST" : "", privacy: .public)")
        }
        // The tail: the list looks at rest while UIKit still moves it.
        if decelerating, deceleration.calm, !tailArrived, Self.arriveOn.contains("tail") {
            tailArrived = true
            arrive("tail")
        }
        return verdict
    }

    // MARK: Stacks: who moved the list while it looked at rest

    /// Stacks of what moved the list at rest: each offset set that is not the list's own correction,
    /// and each content height change made outside FeedListController; and in any state, each bounds-only
    /// set outside the table's layout pass (the offset moved with no contentOffset set: runF a3a5248b's
    /// silent moves before a pan began were each a content height set with a bounds-only set of the same
    /// size, at rest, outside layout) and each offset set while decelerating that is not UIKit's step
    /// (runE 194.86: a table layout pass set the offset back -4.7 mid-fling). Captured as return addresses
    /// (a few microseconds) and named only when kept. Two kinds are kept, both bounded: the first
    /// `firstCap` of each kind in a run (what the list's own passes look like), and for each shifted
    /// frame, up to `frameStackCap` of those captured since the frame before it (what moved that frame),
    /// for at most `shiftedCap` shifted frames. At most about 60 stacks of 30 frames per launch. They go
    /// to the list's trace (its accessibility value) after `stackMarker`, which the UI test attaches.
    private var firstStacks: [String] = []
    private var firstCounts: [String: Int] = [:]
    private var frameStacks: [String] = []
    private var recent: [(at: CFTimeInterval, what: String, addresses: [UInt])] = []
    private var shiftedWithStacks = 0
    private static let firstCap = 6
    private static let frameStackCap = 4
    private static let shiftedCap = 12
    static let stackMarker = "\n--- stacks\n"

    /// The stacks for the list's trace ("" when none).
    var stackText: String {
        let all = frameStacks + firstStacks
        return all.isEmpty ? "" : Self.stackMarker + all.joined(separator: "\n")
    }

    /// What each return address seen in a decelerating callback is, named once (``isDecelerationStep(_:)``).
    private var frameKinds: [UInt: FrameKind] = [:]
    enum FrameKind: Equatable { case notify, step, setter, list, other }

    /// UIKit's deceleration step set the offset this scroll callback reports.
    private func decelerationStepSetThis() -> Bool {
        isStep(Thread.callStackReturnAddresses.prefix(64).map(\.uintValue))
    }

    /// The kinds of these return addresses, each named once.
    func kinds(_ addresses: [UInt]) -> [FrameKind] {
        addresses.map { address in
            if let kind = frameKinds[address] { return kind }
            let kind = Self.kind(of: Self.names([address])[0])
            if frameKinds.count < 4096 { frameKinds[address] = kind }
            return kind
        }
    }

    /// These return addresses (innermost first) are a scroll callback for UIKit's deceleration step.
    func isStep(_ addresses: [UInt]) -> Bool { Self.isDecelerationStep(kinds(addresses)) }

    /// A decelerating callback's move: the scroll's when UIKit's deceleration step made it, else not.
    nonisolated static func decelerationCredit(move: CGFloat, step: Bool) -> (explained: CGFloat, unexplained: CGFloat) {
        step ? (move, 0) : (0, move)
    }

    /// A frame's kind from its "module symbol" name.
    nonisolated static func kind(of name: String) -> FrameKind {
        // UIKit's scroll notification, or (the Feed on PagedList, whose scroll delegate is the list's own) the
        // key-value notification of the offset the model observes: either way the frames after it are the set's.
        if name.contains("_notifyDidScroll") || name.contains("NSKeyValueNotifyObserver") { return .notify }
        // UIKit's deceleration (and its edge bounce): the display link's step sets the offset.
        if ["_smoothScrollSyncWithUpdateTime:", "_smoothScrollWithUpdateTime:", "_smoothScrollDisplayLink:"].contains(where: name.contains) { return .step }
        // The list's DEBUG offset setter (FeedCollectionView.contentOffset), between UIKit's setter and its caller.
        if name.contains("CollectionViewC13contentOffset") { return .setter }
        if name.contains("CmuxMobile") { return .list }
        return .other
    }

    /// From the innermost frame: the callback's own frames up to UIKit's scroll notification, then the
    /// setters; the first frame after them that is the list's (or a test's) code or UIKit's deceleration
    /// step names who set the offset. The step, and only it, is the deceleration's own move. A set from a
    /// scroll callback (the list setting the offset as it scrolls) has that callback's frames first: the
    /// list's.
    nonisolated static func isDecelerationStep(_ kinds: [FrameKind]) -> Bool {
        guard let notify = kinds.firstIndex(of: .notify) else { return false }
        for kind in kinds[(notify + 1)...] {
            switch kind {
            case .step: return true
            case .list: return false
            case .notify, .setter, .other: continue
            }
        }
        return false
    }

    /// The table's offset was set (`FeedCollectionView.contentOffset`).
    func offsetSet(from old: CGFloat, to new: CGFloat, in table: UIScrollView) {
        guard measuring, !isCorrecting, abs(new - old) > 0.5, !table.isTracking, !table.isDecelerating else { return }
        capture("offset", String(format: "offset %+.1f to %.1f", new - old, new))
    }

    /// The table's content height changed (`FeedCollectionView.contentSize`).
    func sizeSet(from old: CGFloat, to new: CGFloat, in table: UIScrollView) {
        guard measuring, abs(new - old) > 0.5, !table.isTracking, !table.isDecelerating else { return }
        capture("size", String(format: "size %+.1f to %.1f", new - old, new), skipping: Self.listControllerSymbol)
    }

    /// FeedListController's methods as `dladdr` names them: mangled (`$s14CmuxMobileFeed0C14ListControllerC…`,
    /// "Feed" a substituted word), so the plain type name never matched (runF a3a5248b: the 6 size stacks
    /// kept were all the list's own commits). The type's own mangled name is that prefix.
    static let listControllerSymbol = _mangledTypeName(FeedListController.self) ?? "FeedListController"

    /// The table's bounds moved with no contentOffset set (`FeedCollectionView.bounds`): UIKit moving the
    /// offset itself. Kept outside the table's layout pass, where the estimate swaps are.
    func boundsSet(from old: CGFloat, to new: CGFloat, in table: UIScrollView) {
        guard measuring, !isCorrecting, !inTableLayout, abs(new - old) > 0.5 else { return }
        let state = table.isTracking ? "tracking" : table.isDecelerating ? "decel" : "rest"
        capture("bounds", String(format: "bounds-only %+.1f to %.1f %@", new - old, new, state))
    }

    private func capture(_ kind: String, _ what: String, skipping: String? = nil) {
        let addresses = Thread.callStackReturnAddresses.dropFirst(3).prefix(30).map { $0.uintValue }
        let now = CACurrentMediaTime()
        if let skipping, Self.names(addresses).contains(where: { $0.contains(skipping) }) { return }
        recent.append((now, what, Array(addresses)))
        if recent.count > 8 { recent.removeFirst(recent.count - 8) }
        if firstCounts[kind, default: 0] < Self.firstCap {
            firstCounts[kind, default: 0] += 1
            firstStacks.append(stackLine(now, what, addresses))
            publishStacks()
        }
    }

    /// A shifted frame: the stacks captured since the frame before it are kept with it.
    private func keepStacks(forShiftAt now: CFTimeInterval, since previous: CFTimeInterval, note: String) {
        guard shiftedWithStacks < Self.shiftedCap else { return }
        shiftedWithStacks += 1
        let these = recent.filter { $0.at > previous }.suffix(Self.frameStackCap)
        frameStacks.append(String(format: "%.2f ", now - startedAt) + "SHIFTED " + note + (these.isEmpty ? " | (no stack since the last frame)" : ""))
        for stack in these { frameStacks.append("  " + stackLine(stack.at, stack.what, stack.addresses)) }
        recent.removeAll()
        publishStacks()
    }

    /// "module symbol" per return address (dladdr: the symbol's mangled name).
    static func names<S: Sequence>(_ addresses: S) -> [String] where S.Element == UInt {
        addresses.map { address in
            var info = Dl_info()
            guard let pointer = UnsafeRawPointer(bitPattern: address), dladdr(pointer, &info) != 0 else { return String(format: "0x%lx", address) }
            let module = info.dli_fname.map { String(cString: $0).split(separator: "/").last.map(String.init) ?? "" } ?? "?"
            let symbol = info.dli_sname.map { String(cString: $0) } ?? String(format: "0x%lx", address)
            return "\(module) \(symbol)"
        }
    }

    private func stackLine<S: Sequence>(_ at: CFTimeInterval, _ what: String, _ addresses: S) -> String where S.Element == UInt {
        String(format: "%.2f ", at - startedAt) + what + " | " + Self.names(addresses).joined(separator: " | ")
    }

    private func publishStacks() {
        guard let table else { return }
        let trace = (table.accessibilityValue ?? "").components(separatedBy: Self.stackMarker).first ?? ""
        table.accessibilityValue = trace + stackText
    }

    private func note(_ line: String) {
        notes.append(String(format: "%.2f ", CACurrentMediaTime() - startedAt) + line)
        if notes.count > 30 { notes.removeFirst(notes.count - 30) }
        publish()
    }

    private func publish() {
        let reading = String(format: "shift samples=%d shifted=%d max=%.2f arrivals=%d against=%d above=%.2f rest=%d arrived=%d stalls=%d paged(n=%d over=%d top=%.2f corr=%.1f)",
                             samples, shiftedFrames, maxShift, arrivals, againstFrames, maxAbove, restFrames, arrived, stalls,
                             librarySamples, libraryShifted, libraryMaxShift, libraryCorrected)
        table?.accessibilityLabel = notes.isEmpty ? reading : reading + " | " + notes.joined(separator: " ; ")
    }
}
/// The finger's own travel over a frame under it, from the pan alone (``FeedShiftProbe``'s drag frames).
struct FeedShiftFinger {
    /// The pan's translation at the last tick while it ran; nil with no finger down or before its pan began.
    private(set) var last: CGFloat?
    /// The list decelerated at the last tick: a finger down now caught it, part of the frame is the deceleration's.
    private(set) var lastDecelerating = false

    /// The pan's translation at a tick, counted only once the pan has changed: before it begins UIKit keeps the
    /// last gesture's translation in it (12158532 read -159 at rest); while it is `.began` UIKit has not moved
    /// the offset by it (it zeroes it, or applies all of it at the first `.changed`: 71f0642d); and with no
    /// finger down there is none.
    static func translation(tracking: Bool, panState: UIGestureRecognizer.State, translation: CGFloat) -> CGFloat? {
        tracking && panState == .changed ? translation : nil
    }

    /// A tick: the finger's travel since the last tick, as the content follows it on screen, when the frame
    /// was under a finger (one down now, and no deceleration at the last tick for it to have caught); else nil,
    /// and the frame is judged by the scroll's callbacks. A frame a finger came down in, at rest, is the finger's:
    /// nothing moves the list then but the finger.
    mutating func tick(tracking: Bool, decelerating: Bool, translation now: CGFloat?) -> CGFloat? {
        defer {
            last = now
            lastDecelerating = decelerating
        }
        guard tracking, !decelerating, !lastDecelerating else { return nil }
        return (now ?? 0) - (last ?? 0)
    }

    /// The read row's shift: its on-screen move less the scroll's (both in screen points).
    static func shift(screenMove: CGFloat, scrollOnScreen: CGFloat) -> CGFloat {
        abs(screenMove - scrollOnScreen)
    }
}
#endif
