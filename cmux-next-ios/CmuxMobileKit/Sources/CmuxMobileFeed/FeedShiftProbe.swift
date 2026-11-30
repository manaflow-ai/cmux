// DEBUG only: the Feed's frame-shift measure for FEED-15 (FeedArrivalShiftUITests).
#if DEBUG && os(iOS)
import CmuxMobileDesign
import CoreFoundation
import OSLog
import QuartzCore
import UIKit
import UIKit.UIGestureRecognizerSubclass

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
/// A drag's translation is its own: it is forgotten in every frame no finger is down, so the next
/// drag's first move is never read against the last drag's travel (green-43: 3 frames of 290 pt
/// in Drag, the previous drag's 300 pt less the slop, with nothing moving on screen). A drag's
/// first move is the finger's by at most the finger's travel so far: an offset move past it (a
/// correction set while the finger rested, undone as the pan begins) is a shift.
///
/// A deceleration that undoes the list's correction reads as the scroll's own move, so the shift
/// would cancel out. Deceleration is smooth and one-way (UIKit slows it by `decelerationRate` each
/// millisecond): a frame that moves back against it (at any speed, the tail too), drops below half
/// the last frame's speed, or moves 2 pt more than its speed gives once the list looks still (under `stillSpeed`) is
/// a jump against the deceleration and counts as a shifted frame of its own. Every decelerating
/// frame's velocity is logged (category `feed-shift`), so such a frame shows in the app log's timeline.
/// A stall is not a jump: a decelerating frame at least `stallFrames` display intervals long, in which
/// the list did nothing (no apply, no correction), is judged with the frame after it, as one span (its
/// move and its time added). A held main thread can only delay the deceleration's motion, never add
/// to it, so over such a span a move back or a move 2 pt past what the speed gives is a jump, as in
/// any frame, and falling short of the speed is the stall's (UIKit's deceleration may not make up the
/// time it was held). The read row is judged in every frame as before. A stall counts as `stalls=`,
/// its length in the notes (a21175ed's Fling pressure84: three tail frames of 2.1 to 4.2 pt "against"
/// with the row unmoved and nothing set; under 60 pt/s a frame needs 53 ms or more for that).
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
    /// Under this speed (pt/s: a point a frame at 60 Hz) the list looks still.
    static let stillSpeed: CGFloat = 60
    /// A frame this many display intervals long or longer is a stall (two frames or more dropped).
    static let stallFrames: Double = 3
    /// The stalls named in the notes (the rest are counted).
    static let stallNoteCap = 8
    /// The rig's one new row on top (FeedStressRig).
    var onArrive: (() -> Void)?

    private weak var table: UITableView?
    private var token: FrameClock.Token?
    private var measuring = false
    private var isCorrecting = false
    private var lastOffset: CGFloat = 0
    private var lastTranslation: CGFloat?
    /// The pan's translation at the last frame (a still finger: under half a point since).
    private var lastFrameTranslation: CGFloat?
    /// The way the last drag moved the offset (+1, -1): a deceleration after it goes the same way.
    private var dragDirection: CGFloat = 0
    /// The offset's move since the last frame that the scroll explains.
    private var explained: CGFloat = 0
    private var last: (id: String, screenY: CGFloat)?
    private var lastRows = 0
    /// The row a test named (`CMUX_MOBILE_FEED_SHIFT_WATCH`), else the top-most visible row.
    private var watched: String? = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEED_SHIFT_WATCH"]
    /// The visible rows above the watched one, where they were on screen last frame.
    private var lastAbove: [String: CGFloat] = [:]
    private(set) var maxAbove: CGFloat = 0
    /// The scroll's own offset move since the last frame while decelerating, and the last frame's.
    private var decelMove: CGFloat = 0
    private var lastDecel: (move: CGFloat, at: CFTimeInterval, velocity: CGFloat?)?
    /// The way this deceleration moves the offset (+1, -1; 0 until known).
    private var decelDirection: CGFloat = 0
    /// The last decelerating frames' speeds (pt/s), newest last, at most 3.
    private var recentSpeeds: [CGFloat] = []
    /// This deceleration's tail arrival was asked for; this touch's was.
    private var tailArrived = false
    private var touchDown: CFTimeInterval?
    private var touchArrived = false
    private(set) var againstFrames = 0
    /// Decelerating frames the main thread held (``stallFrames``), and the list's own correction
    /// during the frame (then a long frame is not a stall).
    private(set) var stalls = 0
    private var correctedThisFrame = false
    /// The span being judged holds a stall (its move and time carried into this frame's).
    private var stallSpan = false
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

    /// The Feed's table: the measure starts when the test's signal comes.
    func attach(_ table: UITableView) {
        guard Self.enabled, self.table == nil else { return }
        self.table = table
        // Diag: the finger's own path, from where it came down (the pan reports nothing before it begins).
        let watch = FeedShiftTouchWatch(target: nil, action: nil)
        watch.onTouch = { [weak self] phase, point in self?.touched(phase, at: point) }
        table.addGestureRecognizer(watch)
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

    /// Diag: the last scroll callbacks and frame edges, kept with each shifted frame.
    private var motion: [String] = []
    private var dragDumps = 0
    private func motionLine(_ line: String) {
        motion.append(String(format: "%.3f ", CACurrentMediaTime() - startedAt) + line)
        if motion.count > 48 { motion.removeFirst(motion.count - 48) }
    }

    /// Diag: every offset, bounds or content height set in any state, in the motion ring; the stacks of
    /// those made while a finger is down and its pan has not begun (where 12158532's silent -150 fell or not).
    private var setStacks: [(at: CFTimeInterval, what: String, addresses: [UInt])] = []
    func diagSet(_ what: String, in table: UITableView) {
        guard measuring else { return }
        let pan = table.panGestureRecognizer
        let state = table.isTracking ? "tracking pan \(pan.state.rawValue)" : table.isDecelerating ? "decel" : "rest"
        motionLine("set " + what + " " + state + (isCorrecting ? " correcting" : "") + (inTableLayout ? " layout" : ""))
        guard table.isTracking, pan.state == .possible || what.hasPrefix("bounds-only") || what.hasPrefix("size") else { return }
        setStacks.append((CACurrentMediaTime(), what + " " + state, Thread.callStackReturnAddresses.dropFirst(2).prefix(30).map { $0.uintValue }))
        if setStacks.count > 6 { setStacks.removeFirst(setStacks.count - 6) }
    }

    /// Diag: where the finger came down (window points) and its pan then.
    private var touchDownY: CGFloat?
    private var dumpAfterFrames = 0
    private func touched(_ phase: String, at point: CGPoint) {
        guard measuring, let table else { return }
        if phase == "down" { touchDownY = point.y }
        let pan = table.panGestureRecognizer
        motionLine(String(format: "touch %@ y %.1f from down %+.1f pan %ld tr %.1f offset %.1f %@", phase, point.y,
                          point.y - (touchDownY ?? point.y), pan.state.rawValue, pan.translation(in: table).y, table.contentOffset.y,
                          table.isTracking ? "tracking" : table.isDecelerating ? "decel" : "rest"))
    }

    /// The offset moved (`scrollViewDidScroll`).
    func scrolled(_ scrollView: UIScrollView) {
        guard measuring else { return }
        let offset = scrollView.contentOffset.y
        let height = scrollView.contentSize.height
        do {
            let pan = scrollView.panGestureRecognizer
            let touchY = pan.numberOfTouches > 0 ? pan.location(in: scrollView.window).y : .nan
            motionLine(String(format: "scroll %+.1f to %.1f %@%@%@ pan %ld tr %.1f touch %.1f from down %+.1f size %+.1f",
                              offset - lastOffset, offset, scrollView.isTracking ? "tracking" : scrollView.isDecelerating ? "decel" : "rest",
                              isCorrecting ? " correcting" : "", inTableLayout ? " layout" : "", pan.state.rawValue,
                              pan.translation(in: scrollView).y, touchY, touchY - (touchDownY ?? touchY), height - lastContentHeight))
        }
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
            let translation = scrollView.panGestureRecognizer.translation(in: scrollView).y
            let part: CGFloat
            if let previous = lastTranslation {
                // The finger moved the content down by its travel: the offset goes the other way.
                part = -(translation - previous)
            } else {
                // The drag's first move (past the pan's slop): the offset follows the finger, by at most
                // its travel so far. The rest is not the scroll's.
                let travel = -translation
                part = min(max(move, min(0, travel)), max(0, travel))
            }
            explained += part
            // A move under the finger that its travel does not explain: who set the offset, and the pan's
            // state then (offsetSet skips the drag, so a shifted drag frame had no stack: 6647838b).
            if abs(move - part) > 0.5 {
                // The callbacks before it, once per drag move like this (capped with the shifted frames' stacks).
                if dragDumps < 6 {
                    dragDumps += 1
                    frameStacks.append(String(format: "%.2f DRAG-UNEXPLAINED move %+.1f finger %+.1f", CACurrentMediaTime() - startedAt, move, part))
                    for line in motion { frameStacks.append("  motion " + line) }
                    for set in setStacks { frameStacks.append("  setstack " + stackLine(set.at, set.what, set.addresses)) }
                    setStacks.removeAll()
                    // And the frames after it: did the read row move on screen?
                    dumpAfterFrames = 3
                }
                let pan = scrollView.panGestureRecognizer
                capture("drag", String(format: "drag offset %+.1f (finger %+.1f) to %.1f pan %ld translation %.1f was %@ touches %ld decel %@ dragging %@",
                                       move, part, offset, pan.state.rawValue, translation,
                                       lastTranslation.map { String(format: "%.1f", $0) } ?? "none", pan.numberOfTouches,
                                       scrollView.isDecelerating ? "yes" : "no", scrollView.isDragging ? "yes" : "no"))
            }
            lastTranslation = translation
            if abs(move) > 0.5 { dragDirection = move > 0 ? 1 : -1 }
        } else if scrollView.isDecelerating {
            lastTranslation = nil
            // Deceleration, the rubber band: UIKit's own motion (the list's own sets are not here:
            // `correcting` took them out of the offset already).
            explained += move
            decelMove += move
        } else {
            // At rest no scroll moves the list: what moves on screen moved for another reason.
            lastTranslation = nil
            unexplained += move
        }
    }

    private func rows(_ table: UITableView) -> Int {
        table.numberOfSections > 1 ? table.numberOfRows(inSection: 1) : 0
    }

    private func frame(at now: CFTimeInterval) {
        guard let table else { return }
        if !table.isTracking {
            // No finger: the next drag's translation starts from zero.
            lastTranslation = nil
            touchDown = nil
            touchArrived = false
        }
        askForTouchArrival(table, at: now)
        let still = looksStill(table)
        let againstShift = checkDeceleration(table, at: now)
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
        let source = table.dataSource as? FeedTableDataSource
        let cells = (table.indexPathsForVisibleRows ?? []).compactMap { path -> (String, CGFloat)? in
            guard path.section == 1, let id = source?.itemIdentifier(for: path), !FeedStacks.isFold(id) else { return nil }
            return ("feed.row.\(id)", table.rectForRow(at: path).minY)
        }
        let rows = cells.filter { $0.1 >= visibleTop - 0.5 }
        let named = watched.flatMap { name in rows.first { $0.0 == name } }
        // The row read last frame, followed by its id while the table shows it (its top may have moved
        // above the screen); else the top-most row whose top is on screen.
        let followed = last.flatMap { was in cells.first { $0.0 == was.id } }
        let read = named ?? followed ?? rows.min { $0.1 < $1.1 }
        // The rows above the read row: none of them may move either (SH-11).
        if let read, !atEdge {
            var above: [String: CGFloat] = [:]
            for row in rows where row.1 < read.1 { above[row.0] = row.1 - table.contentOffset.y }
            for (id, y) in above { if let was = lastAbove[id] { maxAbove = max(maxAbove, abs((y - was) + explained)) } }
            lastAbove = above
        } else {
            lastAbove = [:]
        }
        motionLine(String(format: "frame explained %+.1f unexplained %+.1f %@ read %@ y %.1f", explained, unexplained,
                          table.isTracking ? "tracking" : table.isDecelerating ? "decel" : "rest",
                          read.map { String($0.0.dropFirst("feed.row.".count)) } ?? "-", read.map { $0.1 - table.contentOffset.y } ?? .nan))
        if dumpAfterFrames > 0 {
            dumpAfterFrames -= 1
            if dumpAfterFrames == 0 {
                frameStacks.append(String(format: "%.2f DRAG-AFTER", CACurrentMediaTime() - startedAt))
                for line in motion.suffix(16) { frameStacks.append("  motion " + line) }
                publishStacks()
            }
        }
        let wasExplained = explained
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
        // The row's on-screen move, against the scroll's: content scrolled by `explained` moves rows by its negative.
        let rowShift = abs((screenY - last.screenY) + wasExplained)
        let shift = max(rowShift, againstShift)
        samples += 1
        if shift > 0.5 {
            shiftedFrames += 1
            if still { restFrames += 1 }
            let state = table.isTracking ? "drag" : table.isDecelerating ? "decel" : "rest"
            // The frame's length: a long frame (the main thread held) in which the deceleration lost
            // its motion reads as a decel move against its speed, with no row moved.
            let line = String(format: "shift %.1f (row %.1f, decel %.1f) %@%@ frame %.0f ms screen %+.1f scroll %+.1f offset %+.1f (not scroll %+.1f) size %+.1f %@ [%@]",
                              shift, rowShift, againstShift, state, still ? " still" : "", (now - previousFrame) * 1000, screenY - last.screenY, wasExplained,
                              offsetMove, wasUnexplained, heightMove, String(read.0.dropFirst("feed.row.".count)),
                              wasActions.joined(separator: ", "))
            note(line)
            keepStacks(forShiftAt: now, since: previousFrame, note: line)
        }
        if shift > maxShift { maxShift = shift }
        if samples % 10 == 0 || shift > 0.5 { publish() }
    }

    /// The list looks still this frame: a finger that has not moved half a point, a deceleration
    /// under `stillSpeed`, or no motion at all.
    private func looksStill(_ table: UITableView) -> Bool {
        if table.isTracking {
            let translation = table.panGestureRecognizer.translation(in: table).y
            defer { lastFrameTranslation = translation }
            return abs(translation - (lastFrameTranslation ?? translation)) < 0.5
        }
        lastFrameTranslation = nil
        if table.isDecelerating { return calm }
        return true
    }

    /// The last decelerating frames all moved under `stillSpeed`.
    private var calm: Bool { recentSpeeds.count >= 2 && recentSpeeds.allSatisfy { abs($0) < Self.stillSpeed } }

    /// `touch`: once per touch, while the finger is down and has moved under 20 pt (resting before its
    /// pan begins, or creeping as it begins).
    private func askForTouchArrival(_ table: UITableView, at now: CFTimeInterval) {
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

    /// A decelerating frame's move against the deceleration (a move back at any speed, a drop below
    /// half the last frame's speed, or more than 2 pt once the list looks still): its size, else 0.
    /// Logs each decelerating frame's velocity.
    private func checkDeceleration(_ table: UITableView, at now: CFTimeInterval) -> CGFloat {
        // A stall's move is judged with the next frame's (``stallFrames``).
        var carried = false
        defer {
            if !carried { decelMove = 0 }
            correctedThisFrame = false
        }
        guard table.isDecelerating, !table.isTracking else {
            lastDecel = nil
            stallSpan = false
            decelDirection = 0
            recentSpeeds = []
            tailArrived = false
            return 0
        }
        let move = decelMove
        // Which way it goes: the drag's way (a fling carries on), else its first move's.
        if decelDirection == 0 { decelDirection = dragDirection != 0 ? dragDirection : abs(move) > 0.5 ? (move > 0 ? 1 : -1) : 0 }
        let wasCalm = calm
        var against: CGFloat = 0
        var velocity: CGFloat?
        if let previous = lastDecel, now > previous.at {
            // This frame's own length (the span below may include a stall before it).
            let length = now - lastFrameAt
            if lastFrameAt > 0, length >= Self.stallFrames * nominal, actions.isEmpty, !correctedThisFrame {
                stalls += 1
                if stalls <= Self.stallNoteCap {
                    // What the frame alone read as before stalls were told apart, so a run shows both.
                    let alone = Self.against(move: move, seconds: now - previous.at, previousVelocity: previous.velocity,
                                             direction: decelDirection, calm: wasCalm, stall: false)
                    note(String(format: "stall %.0f ms (decel move %+.1f, at %.0f pt/s; alone it read %@)", length * 1000, move,
                                previous.velocity ?? 0, alone.map { String(format: "%.1f pt against", $0) } ?? "no jump"))
                }
                carried = true
                stallSpan = true
                return 0
            }
            let span = stallSpan
            stallSpan = false
            // Per second, so a long frame (two intervals' move in one) is not taken for a jump.
            let dt = now - previous.at
            let v = move / CGFloat(dt)
            velocity = v
            if let size = Self.against(move: move, seconds: dt, previousVelocity: previous.velocity,
                                       direction: decelDirection, calm: wasCalm, stall: span) {
                against = size
                againstFrames += 1
            }
            log.notice("FEEDSHIFT decel t=\(now, format: .fixed(precision: 3)) move=\(Double(move), format: .fixed(precision: 2)) v=\(Double(v), format: .fixed(precision: 1)) prev_v=\(Double(previous.velocity ?? 0), format: .fixed(precision: 1))\(against > 0 ? " AGAINST" : "", privacy: .public)")
        }
        if let velocity {
            recentSpeeds.append(velocity)
            if recentSpeeds.count > 3 { recentSpeeds.removeFirst() }
        }
        lastDecel = (move, now, velocity)
        // The tail: the list looks at rest while UIKit still moves it.
        if calm, !tailArrived, Self.arriveOn.contains("tail") {
            tailArrived = true
            arrive("tail")
        }
        return against
    }

    /// A decelerating frame's move (or a span with a stall in it, ``stallFrames``) against the
    /// deceleration, else nil: a move back at any speed, a drop below half the last frame's speed, or,
    /// once the list looks still (`calm`), a move 2 pt off what that speed gives over `seconds`. Over a
    /// span with a stall only a move back or 2 pt past the speed counts: a held main thread delays the
    /// deceleration's motion, never adds to it.
    nonisolated static func against(move: CGFloat, seconds: CFTimeInterval, previousVelocity: CGFloat?, direction: CGFloat,
                        calm: Bool, stall: Bool) -> CGFloat? {
        let velocity = move / CGFloat(seconds)
        let given = (previousVelocity ?? 0) * CGFloat(seconds)
        let reversed = direction != 0 && move * direction < -0.5
        let dropped = !stall && (previousVelocity.map { abs($0) > 240 && abs(velocity) < abs($0) * 0.5 } ?? false)
        let jumped = calm && (stall ? abs(move) - abs(given) > 2 : abs(move - given) > 2)
        return reversed || dropped || jumped ? abs(move - given) : nil
    }

    // MARK: Stacks: who moved the list while it looked at rest

    /// Stacks of what moved the list at rest: each offset set that is not the list's own correction,
    /// and each content height change made outside FeedListController. Captured as return addresses (a
    /// few microseconds) and named only when kept. Two kinds are kept, both bounded: the first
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

    /// The table's offset was set (`FeedCollectionView.contentOffset`).
    func offsetSet(from old: CGFloat, to new: CGFloat, in table: UITableView) {
        guard measuring, !isCorrecting, abs(new - old) > 0.5, !table.isTracking, !table.isDecelerating else { return }
        capture("offset", String(format: "offset %+.1f to %.1f", new - old, new))
    }

    /// The table's content height changed (`FeedCollectionView.contentSize`).
    func sizeSet(from old: CGFloat, to new: CGFloat, in table: UITableView) {
        guard measuring, abs(new - old) > 0.5, !table.isTracking, !table.isDecelerating else { return }
        capture("size", String(format: "size %+.1f to %.1f", new - old, new), skipping: "FeedListController")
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
        for line in motion { frameStacks.append("  motion " + line) }
        recent.removeAll()
        publishStacks()
    }

    /// "module symbol" per return address (dladdr: the symbol's mangled name).
    private static func names<S: Sequence>(_ addresses: S) -> [String] where S.Element == UInt {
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
        let reading = String(format: "shift samples=%d shifted=%d max=%.2f arrivals=%d against=%d above=%.2f rest=%d arrived=%d stalls=%d",
                             samples, shiftedFrames, maxShift, arrivals, againstFrames, maxAbove, restFrames, arrived, stalls)
        table?.accessibilityLabel = notes.isEmpty ? reading : reading + " | " + notes.joined(separator: " ; ")
    }
}
/// Diag: reads where a finger comes down and each move after, beside the list's pan. It never
/// recognizes and cancels nothing, so the list and its rows see every touch as before.
final class FeedShiftTouchWatch: UIGestureRecognizer, UIGestureRecognizerDelegate {
    var onTouch: (@MainActor (String, CGPoint) -> Void)?

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        delegate = self
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if let touch = touches.first { onTouch?("down", touch.location(in: nil)) }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        if let touch = touches.first { onTouch?("move", touch.location(in: nil)) }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if let touch = touches.first { onTouch?("up", touch.location(in: nil)) }
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        if let touch = touches.first { onTouch?("cancel", touch.location(in: nil)) }
        state = .failed
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#endif
