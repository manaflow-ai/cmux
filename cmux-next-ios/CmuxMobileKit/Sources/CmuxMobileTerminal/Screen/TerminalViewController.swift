#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileDesign
import CmuxMobileSupport
import CmuxMobileTransport
import CmuxSurfaceLatency
import GhosttyNextKit
import SwiftUI
import UIKit
import OSLog

/// Why the PTY is resized and when the mirror is reset (DEBUG diagnosis of
/// resize/replay loops: `log stream --predicate 'category == "terminal-sizing"'`).
private let sizingLog = Logger(subsystem: "dev.cmux.mobile", category: "terminal-sizing")

/// Lays out the terminal screen in UIKit, where keyboard tracking is exact:
///
/// - The bottom stack (key row over the composer, classic cmux iOS's dock) is
///   pinned to the docked keyboard (`MobileKeyboardDock`, the keyboard layout
///   guide while it follows the keyboard), so it rides the keyboard's own
///   animation and interactive dismissal.
/// - Non-TUI: the Ghostty surface lives inside a `UIScrollView` whose content
///   height is the session's rows times the cell height. The surface is placed
///   at a row boundary in content coordinates and Ghostty's viewport is moved to
///   that row with a synchronous draw; the scroll view supplies the sub-row
///   pixel offset and its physics. Content runs under the toolbar and the
///   composer with the soft scroll edge effect.
/// - TUI (alternate screen): scrolling is off. The surface sits in a clip view
///   whose bottom is constrained to the composer's top and whose top is the
///   toolbar's bottom: the grid keeps its rows, follows the keyboard exactly and
///   is clipped at the top while the keyboard is up. Hard top edge.
///
/// Two chromes share this layout:
///
/// - `.standalone` (`TerminalScreen`): a navigation bar above, the safe area
///   below. The stack rests 8 pt above the home indicator.
/// - `.embedded` (a workspace tab inside CmuxTabsKit): TabsKit owns the
///   status bar and the floating toolbar; the controller is told how much of
///   the page they cover (`setEmbeddedInsets`). The stack then rests where
///   TabsKit puts a tab accessory (8 pt above the toolbar capsule) and rides
///   the keyboard from there. The stack stays in this controller (not in
///   TabsKit's SwiftUI accessory row) so the TUI clip, the scroll insets and
///   the stack are solved by one Auto Layout pass inside the keyboard's own
///   animation: the TUI frame cannot drift from the composer.
@MainActor
final class TerminalViewController: UIViewController, UIScrollViewDelegate {
    let model: TerminalModel
    let chrome: TerminalChrome
    let surface = TerminalSurfaceView(frame: .zero)
    /// Embedded: what TabsKit's status bar area (top) and toolbar (bottom,
    /// up to 8 pt above the capsule) cover, and the screen's side safe-area
    /// insets (left, right: iPhone Duo's vertical bar on one side).
    private var embeddedInsets = UIEdgeInsets.zero
    /// The rows, the full-screen app's area and the composer stack keep between the side
    /// insets (constants: the left inset, minus the right one); the page's black runs under them.
    private var bandLeft: [NSLayoutConstraint] = []
    private var bandRight: [NSLayoutConstraint] = []
    /// Stack bottom <= the chrome's resting line (safe area or toolbar).
    private var stackRestingLimit: NSLayoutConstraint!
    private var tuiTop: NSLayoutConstraint!
    /// Embedded: the strip under TabsKit's top bar, the top scroll edge's container, which shapes the
    /// system's edge to the bar (`TopBarEdgeShelf`).
    private let topShelf = TopBarEdgeShelf()

    private let scrollView = TerminalScrollView()
    private let tuiClip = UIView()
    private let tuiHost = UIView()
    /// Clips the area's height (`tuiHost`): rows the surface shifts above it
    /// (the cursor row kept on screen while a taller grid is fed behind the
    /// held still) never show in the sub-row band over row 1. As wide as
    /// the page's clip, so a panned or wider grid reaches the side padding.
    private let tuiAreaClip = UIView()
    private let bottomStack = UIView()
    private let bottomBacking = UIView()
    /// The page's rows until the Mac's are drawn (``TerminalPageCover``): over the
    /// surface, under the dock.
    private let coverLayout = TerminalCoverLayout()
    private var coverBottom: NSLayoutConstraint!
    /// The cover's view (tests: where it lies in the page).
    private(set) var coverView: UIView?
    /// The key row, the composer and the Jump to bottom row (tests).
    var dockView: UIView { bottomStack }
    /// 24 pt fade above the composer card, shown only while rows are scrolled
    /// under it, so the row the card's edge cuts reads as "more below" (R2-6).
    private let bottomFade = GradientView()
    /// The last frame, held over the surface while a resize's mirror reset
    /// and replay are drawn, so the page never shows a black frame (R2-3).
    private var freezeView: UIView?
    /// The page as it was when the app left the foreground with this phone's
    /// grid on the Mac (`appActiveChanged`).
    private var backgroundStill: UIView?
    /// The held frame waits for the mirror reset of the reclaim's resize:
    /// output before it is the Mac's wider grid, never shown.
    private var holdAwaitsReset = false
    private var freezeBatches = 0
    private var freezeStarted: CFTimeInterval = 0
    /// A reset's replay being fed: layout waits for all of it.
    private var replayGate = TerminalReplayGate()
    /// M-SIZELOG (G-07): when the last reset came and the bytes of its replay.
    private var replayStartedAt: CFTimeInterval?
    private var replayBytes = 0
    /// Holds the key row; Hide Toolbar folds it to 0 and hides it. The row
    /// keeps its 28 pt layout pinned to the top.
    private let keyBarClip = UIView()
    private lazy var scrollToBottomButton: UIButton = {
        if #available(iOS 26, *) {
            return UIButton(configuration: .glass())
        }
        let button = UIButton(type: .system)
        button.backgroundColor = .secondarySystemBackground
        button.layer.cornerRadius = 18
        button.layer.cornerCurve = .continuous
        return button
    }()
    private var scrollButtonVisibility = JumpToBottomVisibility()
    private var keyBarHost: UIHostingController<TerminalKeyBar>!
    private var composerHost: UIHostingController<TerminalComposer>!
    /// The Jump to bottom row, the stack's top row (CMUX-10).
    private var jumpRowHost: UIHostingController<TerminalJumpToBottomRow>!
    private var tuiHeight: NSLayoutConstraint!
    /// The terminal's background from the area's last row down to the
    /// composer: while the keyboard hides, the gap that opens below the old
    /// (shorter) grid shows nothing live or stale (the surface reaches below
    /// the area).
    private let tuiBelowCover = UIView()

    /// Rows of the local grid: the screen plus the largest keyboard, so the
    /// surface covers the old and new visible ranges during a keyboard animation.
    private var surfaceRows = 0
    /// The page's rows: between the toolbar and the composer stack's resting
    /// top; for a full-screen app, above the soft keyboard when it is up
    /// (`TerminalGridSizing`).
    private var tuiRows = 0
    /// How far the TUI grid is moved down while the keyboard covers its
    /// bottom, so the cursor's row stays on screen (`TerminalGridSizing.keyboardLift`).
    private var tuiKeyboardLift: CGFloat = 0
    private var gridColumns = 0
    private var cell = CGSize.zero
    /// The Mac's grid when it is not the phone's (PROTOCOL.md "Terminal
    /// sizing policy"): the mirror takes its columns, the page pans sideways
    /// and a full-screen app is letterboxed or shifted (`TerminalHostGridLayout`).
    private var tuiPanX: CGFloat = 0
    private var tuiRowShift = 0
    /// The mirror width the last layout gave the surface, for `syncHostGrid`.
    private var mirrorWidth: CGFloat = 0
    /// The Mac's grid when it differs from the phone's (docs/shared-terminal-sizing.md
    /// "Showing the bounds"): "30×12 · set by Rig Mac" in the letterbox below
    /// a shorter grid, on the primary screen and in a full-screen app, or the
    /// compact "120×40" in the terminal area's top-trailing corner when the
    /// grid fills it. In the page's view, over the rows and under the dock.
    private let hostGridNote = UILabel()
    /// Where `hostGridNote` goes (`applyHostGridNote`); `positionHostGridNote`
    /// places it from this without building any text.
    private var hostGridNoteSpot = HostGridNoteSpot.none
    /// The Mac's rows the last layout used: a rows-only change lays out again (`syncHostGrid`).
    private var laidOutHostRows: Int?
    /// The primary screen shows a shorter Mac grid whole, pinned to the top
    /// (`pinsHostGrid`), as of the last layout: the document ends at its last
    /// row and starts no lower than its first.
    private var documentPinsHostGrid = false
    /// The chip's size for its text at its font size (measured once per
    /// text and Dynamic Type size).
    private var hostGridChipSize: (text: String, pointSize: CGFloat, size: CGSize)?
    /// The phone's own grid as last sent to the Mac (`sendResize`), and the
    /// one before it while that send may still be on its way. The Mac's grid
    /// at either is the phone's own: no note and no pin, or the page would
    /// jump and blame another device for the phone's own resize in flight.
    private var sentGrid: TerminalResizeSettle.Size?
    private var sentGridBefore: TerminalResizeSettle.Size?
    private lazy var tuiHorizontalPan: UIPanGestureRecognizer = {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(tuiPanned(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        return pan
    }()
    private var tuiPanStartX: CGFloat = 0
    /// The Mac's columns as of the bytes fed so far (``TerminalSessionEvent/hostGrid(columns:rows:)``,
    /// taken in feed order); nil until the first, then the session's value.
    var appliedHostColumns: Int?
    /// The Mac's rows as of the same bytes (taken with the columns).
    var appliedHostRows: Int?
    /// The device that set the Mac's grid, when the size state names it
    /// (set by the size-state model; nil until then).
    var hostGridOwner: String? {
        didSet {
            guard hostGridOwner != oldValue else { return }
            // The Mac answered the phone's last resize (the owner changed).
            sentGridBefore = nil
            applyHostGridNote()
        }
    }
    /// The Mac's rows as of the bytes fed so far (`appliedHostRows`), else
    /// the session's: the row shift and the screen's top use the grid the
    /// bytes were sent for, not one parsed ahead of them.
    var feedHostRows: Int? { appliedHostRows ?? model.session.remoteRows }
    /// Ghostty's scrollbar: total rows, viewport top row, visible rows.
    private var scrollbar = (total: 0, offset: 0, visible: 0)
    /// The session's document: absolute rows from the first row with text
    /// (never the blank rows above the Mac's screen) to the cursor's row.
    private var document: TerminalDocumentLayout?
    /// Text selection over the rows (G-14).
    let selection = TerminalSelectionController()
    /// Selection in a full-screen app (vim, htop): a long press always selects,
    /// like Shift-drag on the Mac when the app captures the mouse (G-14).
    let tuiSelection = TerminalSelectionController()
    /// Find… over the rows (the system find bar), scrollback included.
    let finder = TerminalFindController()
    /// Copy Mode (the Mac's Toggle Copy Mode): vi keys over the rows, Select Text… by touch.
    let copyMode = TerminalCopyModeController()
    /// The whole screen's rows, read once per scrollbar state while Copy Mode walks rows
    /// Ghostty cannot address one at a time (deep scrollback).
    private var copyModeRows: (key: [Int], rows: [String])?
    /// The shell's tap, and whether its touch landed on a moving page (that tap only
    /// stops the page, as in UIKit; it never opens the link under it).
    private weak var shellTap: UITapGestureRecognizer?
    private var tapStoppedScroll = false
    /// A vertical drag in a full-screen app scrolls the app (T-SCROLL-12).
    private let tuiScroll = TerminalTUIScrollController()
    /// A tap in a full-screen app: a click when the app asked for the mouse,
    /// and it focuses the terminal (not a tap that stops a fling).
    private lazy var tuiTap = UITapGestureRecognizer(target: self, action: #selector(tuiTapped(_:)))
    private var documentRows: Int { document?.rowCount ?? 0 }
    /// First absolute row of the document (content y 0).
    private var originRow: Int { document?.originRow ?? 0 }
    private var viewportTop = -1
    /// Ghostty's viewport for reading the cursor's row (termqa N3).
    private var viewportTracker = TerminalViewportTop()
    /// The viewport top row of the frame on screen.
    private var presentedTop = 0
    private var documentTotal = 0
    private var outputSinceProbe = false
    /// Row signatures of the frame on screen (the last one read).
    private var presentedRows: [UInt64]?
    /// The scrollback viewport a read frame confirmed: frames after it are
    /// placed without a pixel read until something moves the viewport.
    private var steadyViewport: TerminalSteadyViewport?
    /// Presents placed with and without a pixel read (the frame log reports them).
    private(set) var presentReads = 0
    private(set) var presentSkips = 0
    #if DEBUG
    var presentLog: [String] = []
    private var presentDebug = ""
    #endif
    /// Viewports requested before the current one (frames for them may still arrive).
    private var recentTops: [Int] = []
    /// The one owner of the scroll position (verify/terminal-scroll-model.md).
    private var scroll = TerminalScrollModel()
    private var following: Bool { scroll.isFollowing }
    /// Back from the alternate screen: until the user scrolls, Ghostty's
    /// latest viewport report places the surface. Frames on screen then
    /// have no earlier primary-screen frame to be matched against, and the
    /// first report after the switch can still describe the alternate screen.
    private var placesFromReport = false
    /// V5-1 rule switch for A/B on the rig (`-CmuxMobileNoJumpAwait` turns it off).
    private static let jumpAwaitsFrame = !CommandLine.arguments.contains("-CmuxMobileNoJumpAwait")
    private var refreshAfterTUI = false
    private(set) var started = false
    private var fling: FlingAnimator?
    /// Jump to bottom's animated scroll, while it runs (CMUX-10).
    private var glide: EdgeGlide?
    /// What the dock shows (key row, composer) and the soft keyboard's state.
    private var dock = TerminalDockVisibility()
    /// The dock while the tab zoom has the page (`TerminalZoomDock`).
    private var zoomDock = TerminalZoomDock()
    /// The dock came back while the page was in no window: it fades in when the page is shown.
    private var dockReturnsWhenShown = false
    /// The old grid's rows, kept on the composer until the Mac's replay at
    /// the page's new rows is in (`TerminalTUIGridHold`): the soft keyboard
    /// or a chrome change.
    private var tuiGridHold = TerminalTUIGridHold()
    private var tuiGridHoldExpiry: Task<Void, Never>?
    private var keyboardMovement = 0
    /// The Mac's redraw at fewer rows that waits for the keyboard to stop
    /// (`TerminalKeyboardReplayHold`).
    private var replayHold = TerminalKeyboardReplayHold()
    /// The replay at a new grid is parsed while the held frame is up: the
    /// area takes its new rows in the same pass that drops the held frame
    /// (`unfreeze`), after Ghostty presented the new grid, so no frame shows
    /// the new grid in the old area or the still where the area was.
    private var areaSwapPending = false
    /// When the keyboard's current movement ends (its notified duration).
    private var keyboardMoveEnds: CFTimeInterval = 0
    #if DEBUG
    /// DEBUG frame pacing while the page is dragged or decelerates: the gap
    /// between scroll callbacks (one per displayed frame while moving) and
    /// the main-thread time each callback took.
    struct ScrollMeter {
        var frames = 0, over17 = 0
        var longestMs = 0.0, longestStepMs = 0.0
        var last: CFTimeInterval = 0
        mutating func step(start: CFTimeInterval, end: CFTimeInterval, active: Bool) {
            guard active else { last = 0; return }
            if last > 0 {
                let gap = (start - last) * 1000
                frames += 1
                longestMs = max(longestMs, gap)
                if gap > 17.5 { over17 += 1 }
            }
            longestStepMs = max(longestStepMs, (end - start) * 1000)
            last = start
        }
    }
    private var scrollMeter = ScrollMeter()
    /// G-04: in-app frame intervals (`-CmuxMobileFrameLog`).
    private lazy var frameLog: TerminalFrameLog = {
        let log = TerminalFrameLog(surfaceName: model.title, frameDuration: 1.0 / Double(max(60, UIScreen.main.maximumFramesPerSecond)))
        log.phaseProvider = { [weak self] in
            guard let self else { return "gone" }
            switch self.scroll.state {
            case .following: return "following"
            case .reading: return "reading"
            case .interacting: return "interacting"
            }
        }
        log.blankProvider = { [weak self] in self?.legibleRowsBlank ?? false }
        return log
    }()

    /// `-CmuxMobileFrameLog`: the drawn cursor cell's and the document's last row's
    /// bottom edges against the composer card's top (page points) whenever
    /// they change while following. "drawn" is Ghostty's cursor cell in the
    /// presented surface, converted to the page (what the person sees); the
    /// document's row is the layout's own claim (round 11 N3: it said gap 0
    /// while the last row was under the card).
    private var lastPinLog = ""
    private func logPin() {
        guard TerminalFrameLog.isEnabled, following, let document, cell.height > 0 else { return }
        let lastRowBottom = document.contentY(ofRow: document.endRow, cellHeight: cell.height) - scrollView.contentOffset.y
        let composerTop = bottomStack.frame.minY
        // What is drawn: the cursor's cell in the frame on screen (termqa N3:
        // the document's end said gap 0 while the cursor row was drawn under
        // the card).
        let cursorBottom = surface.visibleCursorCell.map { surface.convert($0, to: view).maxY }
        let gap = TerminalDocumentLayout.drawnGap(composerTop: composerTop, lastRowBottom: lastRowBottom, cursorRowBottom: cursorBottom)
        let line = String(format: "pin: last row bottom %.1f, cursor row bottom %@, composer top %.1f, gap %.1f pt (keyboard %@, composer %.0f pt, rows %d)",
                          lastRowBottom, cursorBottom.map { String(format: "%.1f", $0) } ?? "-", composerTop, gap,
                          model.keyboardVisible ? "up" : "down", composerHost?.view.bounds.height ?? 0, document.rowCount)
        guard line != lastPinLog else { return }
        lastPinLog = line
        sizingLog.notice("\(line, privacy: .public)")
    }

    /// Times `body` as the screen's main-thread work in this frame and marks
    /// it with a signpost (G-04). DEBUG only; release builds call `body`.
    private func measured<T>(_ name: StaticString, _ body: () -> T) -> T {
        let probe = TerminalScrollProbe.shared
        guard TerminalFrameLog.isEnabled || flickerTrace != nil || probe != nil else { return body() }
        let state = TerminalFrameLog.signposter.beginInterval(name)
        let start = CACurrentMediaTime()
        let cpuStart = probe == nil ? 0 : clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        measureDepth += 1
        defer {
            measureDepth -= 1
            // Nested work is already inside the outer interval's time.
            let end = CACurrentMediaTime()
            let elapsed = end - start
            frameLog.work("\(name)", elapsed, outermost: measureDepth == 0)
            flickerTrace?.work("\(name)", elapsed, outermost: measureDepth == 0)
            // The probe's account of how long the main thread is held: the step, and its own CPU time.
            if let probe {
                let cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- cpuStart) / 1_000_000
                probe.worked("\(name)", start: start, end: end, cpuMs: cpuMs, at: scrollbar.total, depth: measureDepth)
            }
            TerminalFrameLog.signposter.endInterval(name, state)
        }
        return body()
    }
    private var measureDepth = 0

    #if DEBUG
    /// `-CmuxMobileTerminalLiveProbe rows|frames`: the scroll probe on a real session, every frame and
    /// stall to `Documents/live-probe.ndjson`, a new file at each launch (`frames`: no pixel read per
    /// frame; anything else reads them). The screen shown last is the one measured. Geometry and
    /// timings only: no terminal text.
    private func startLiveProbeIfAsked() {
        guard let mode = UserDefaults.standard.string(forKey: "CmuxMobileTerminalLiveProbe"), !mode.isEmpty else { return }
        let readRows = mode != "frames"
        if let probe = TerminalScrollProbe.shared {
            guard probe.live != nil else { return }
            probe.sample = { [weak self] in self?.scrollProbeSample(readRows: readRows) }
            probe.note("screen shown")
            return
        }
        guard let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let probe = TerminalScrollProbe()
        probe.live = TerminalScrollProbe.LiveLog(url: documents.appendingPathComponent("live-probe.ndjson"))
        probe.flooding = true
        probe.sample = { [weak self] in self?.scrollProbeSample(readRows: readRows) }
        TerminalScrollProbe.shared = probe
        probe.start()
        probe.note("live probe on (\(mode)), wall \(Date().timeIntervalSince1970)")
    }
    #endif

    /// Counts something the screen did, by the page's phase (`TerminalScrollProbe`; nothing without one).
    private func probeCount(_ name: String) {
        guard let probe = TerminalScrollProbe.shared else { return }
        probe.count(name, phase: probePhase)
    }

    /// Something the screen did, for the probe's timeline (nothing without one).
    private func probeNote(_ text: @autoclosure () -> String) {
        guard let probe = TerminalScrollProbe.shared else { return }
        probe.note(text())
    }

    /// A rebuild's milestone (`parsed`, `placed`, `released`), for the probe's account of how long
    /// the main thread was held in it (nothing without one).
    private func probeRebuild(_ step: String, bytes: Int = 0) {
        TerminalScrollProbe.shared?.rebuild(step, rows: scrollbar.total, bytes: bytes)
    }

    /// The text of the first row a person reads, for the probe's timeline: the same row before a
    /// rebuild and after it means the reader kept their place.
    private var probeTopRow: String {
        guard !model.isTUI, cell.height > 0, document != nil else { return "-" }
        let row = originRow + Int(ceil(max(0, scrollView.contentOffset.y + scrollView.contentInset.top) / cell.height))
        // A real session's recorder keeps no terminal text: the row's number only.
        guard TerminalScrollProbe.shared?.live == nil else { return "top row \(row)" }
        let text = probeRows(near: row)(row) ?? "?"
        return "top row \(row) '\(text.trimmingCharacters(in: .whitespaces).prefix(24))'"
    }

    /// A row's text for the probe. Rows near the end are addressed from the end, by the
    /// scrollbar's last report, and read as a row further down once output is parsed after it
    /// (the same row read twice a millisecond apart gave two lines): those are read from the
    /// whole screen, which numbers every row from the first. So is a row the report does not
    /// reach: a still can go a moment before the report for the reader's viewport is heard of,
    /// and their rows read as nothing then (`top row 8032 '?'`).
    private func probeRows(near row: Int) -> (Int) -> String? {
        if row + 2 * TerminalReadingMark.length + 12 > scrollbar.total - surface.grid.rows, let screen = surface.screenRowTexts() {
            return { $0 >= 0 && $0 < screen.count ? screen.rows[$0] : nil }
        }
        let reader = rowReader
        var whole: [String]?
        return { [surface] row in
            guard row >= 0 else { return nil }
            if let text = reader.text(TerminalAbsoluteRow(row)) { return text }
            if whole == nil { whole = surface.screenRowTexts()?.rows ?? [] }
            guard let whole, row < whole.count else { return nil }
            return whole[row]
        }
    }

    /// The rows a rebuild put the reader back on (the mark's rows at its anchor) and the row
    /// they were put at, checked against the mirror's rows when the still goes.
    private var probePlaced: (head: [String], row: Int, screenRows: Int, total: Int)?

    /// Where those rows are, read row by row through the viewport: at the row they were put at
    /// (+0), or some rows from it (the place moved by as much when the still went).
    private func probePlaceCheck() -> String {
        guard let placed = probePlaced else { return "" }
        probePlaced = nil
        guard placed.head.contains(where: { !$0.isEmpty }) else { return "; place check: blank rows" }
        let rowText = probeRows(near: placed.row)
        func trimmed(_ text: String) -> String {
            var text = Substring(text)
            while let last = text.last, last == " " || last == "\n" || last == "\r" || last == "\t" { text = text.dropLast() }
            return String(text)
        }
        let about = "(screen read \(placed.screenRows) rows at a report of \(placed.total); now \(scrollbar.total)/\(scrollbar.offset), asked \(viewportTop))"
        var unread = 0
        for distance in 0...12 {
            for shift in distance == 0 ? [0] : [-distance, distance] {
                var same = true
                for (index, expected) in placed.head.enumerated() {
                    guard let text = rowText(placed.row + shift + index) else {
                        unread += 1
                        same = false
                        break
                    }
                    if trimmed(text) != trimmed(expected) {
                        same = false
                        break
                    }
                }
                if same { return "; place check: the reader's rows are at \(shift >= 0 ? "+" : "")\(shift) of row \(placed.row) \(about)" }
            }
        }
        return "; place check: the reader's rows are not within 12 rows of row \(placed.row), \(unread) unread \(about)"
    }

    /// The numbered line at the top of the band a person reads, and that row's top below the
    /// band's (`TerminalScrollProbe.tracksTop`): the fake Mac's history lines are "+ 009132  let …".
    ///
    /// Not read while Ghostty's viewport is on its way to the rows last asked for: a row is read
    /// through the viewport as last reported, and between a request and its report that is some
    /// rows off (a line 25 rows away for one frame, each time a fling's viewport moved on).
    private var probeTopLine: (number: Int, below: CGFloat)? {
        guard !model.isTUI, cell.height > 0, document != nil, scrollbar.total > 0, scrollbar.offset == viewportTop else { return nil }
        let top = scrollView.contentOffset.y + scrollView.contentInset.top
        let index = Int(ceil(max(0, top) / cell.height))
        guard let text = rowReader.text(TerminalAbsoluteRow(originRow + index)) else { return nil }
        let digits = text.drop { !$0.isNumber }.prefix { $0.isNumber }
        guard digits.count == 6, let number = Int(digits) else { return nil }
        return (number, CGFloat(index) * cell.height - top)
    }

    /// The frame on screen as it was presented, for the probe.
    private var probeFrame: (presents: Int, rows: [UInt64])?

    /// How far rebuilds have moved the content under the page (`placeRebuiltRows`), for the probe.
    private var probeContentMoved: CGFloat = 0

    /// How the frames since the last sample were placed.
    private var placeDebug = ""

    private var probePhase: TerminalScrollProbe.Phase {
        switch scroll.state {
        case .following: .following
        case .reading: .reading
        case .interacting: .interacting
        }
    }

    /// The page as it is about to be committed, for `TerminalScrollProbe`: its phase and offset, where
    /// the frame on screen lies, and the signatures of the rows a person can read.
    /// `readRows` false leaves the pixels alone (a hitch run on a phone: the read is main-thread work too).
    func scrollProbeSample(readRows: Bool = true) -> TerminalScrollProbe.Sample? {
        guard cell.height > 0, surfaceRows > 0, view.window != nil else { return nil }
        let offset = scrollView.contentOffset.y
        let legibleTop = offset + scrollView.contentInset.top
        let legibleBottom = offset + min(scrollView.bounds.height, bottomStack.frame.minY)
        let first = Int(floor((legibleTop - surface.frame.minY) / cell.height))
        let last = Int(ceil((legibleBottom - surface.frame.minY) / cell.height))
        // A frame that lies wholly above or below the rows on screen has no legible rows: an empty band.
        let lower = min(max(0, first), surfaceRows)
        let band = lower..<max(lower, min(surfaceRows, last))
        let scale = view.window?.screen.scale ?? surface.renderScale
        let skip = model.isTUI || freezeView != nil || document == nil || replayGate.isReplaying
        var sample = TerminalScrollProbe.Sample(
            phase: probePhase, skip: skip, offsetY: offset, bottomY: maxOffsetY, cellHeight: cell.height,
            presentedTop: presentedTop, surfaceMinY: surface.frame.minY, legibleTop: legibleTop, legibleBottom: legibleBottom,
            immutableBelow: max(0, scrollbar.total - (feedHostRows ?? surface.grid.rows)), blank: legibleRowsBlank,
            // A mirror being rebuilt with no still over it is read too: what a person sees meanwhile.
            signatures: model.isTUI || freezeView != nil || document == nil || band.isEmpty || !readRows ? nil
                : surface.presentedRowSignatures(rowHeight: Int((cell.height * scale).rounded()), band: band))
        sample.replaying = replayGate.isReplaying
        sample.held = freezeView != nil
        // The first frames after a rebuild's still show the rows it showed.
        if let held = probeHeldRows, freezeView == nil, let now = sample.signatures {
            if CACurrentMediaTime() > held.until { probeHeldRows = nil } else { sample.otherRows = held.rows.shown(by: now, top: presentedTop) == false }
        }
        // The rows changed since the frame was presented: Ghostty drew its next frame into the buffer on screen.
        if let now = sample.signatures {
            if let frame = probeFrame, frame.presents == surface.presents {
                let read = zip(frame.rows, now).filter { $0 != TerminalPresentMatch.unread && $1 != TerminalPresentMatch.unread }
                sample.redrawn = read.count >= 4 && read.filter { $0 != $1 }.count * 10 > read.count * 3
            } else {
                probeFrame = (surface.presents, now)
            }
        }
        // By the order of the draws, whatever its rows look like: a frame from before the viewport it is placed at.
        sample.olderFrame = !model.isTUI && freezeView == nil && surface.frameOrder.shows(viewportAt: presentedTop) == .no
        sample.contentHeight = scrollView.contentSize.height
        let displacement = surface.frame.minY - CGFloat(presentedTop - originRow) * cell.height
        sample.displaced = abs(displacement) > 0.5
        sample.spareRows = frameSpareRows
        // Down to the document's end, by fewer rows than a frame holds beyond the page: rows parsed and not drawn yet.
        sample.displacedToEnd = displacement > 0.5 && displacement <= CGFloat(sample.spareRows) * cell.height
            && surface.frame.maxY >= scrollView.contentSize.height - 0.5
        // UIKit's rubber band at the newest rows of a page that follows: the frame is at its rows and shows them
        // down to its last, and the document ends fewer rows below it than a frame holds beyond the page.
        sample.bandAtEnd = scroll.isFollowing && scrollView.isDecelerating && !scrollView.isTracking && !sample.displaced
            && surface.frame.minY <= legibleTop + 0.5 && surface.frame.maxY < legibleBottom
            && scrollView.contentSize.height - surface.frame.maxY <= CGFloat(sample.spareRows) * cell.height
        sample.decelerating = scrollView.isDecelerating && !scrollView.isTracking
        sample.fingerDown = scrollView.isTracking || scrollView.panGestureRecognizer.numberOfTouches > 0
        sample.topLift = topBounceLift
        sample.jumpRowMissing = model.isScrolledUp && !jumpRowShown && !model.isTUI
        sample.jumpRowHides = model.jumpRowHides
        sample.jumpRowShows = model.isScrolledUp
        if let thumb = scrollProbeThumb, thumb.alpha > 0.01, !thumb.isHidden {
            sample.thumbOverBar = chromeTop - (scrollView.convert(thumb.frame.origin, to: view).y - topBounceLift)
        }
        sample.rebuilding = rebuild != nil || replayGate.isReplaying || rebuildAwaitsReport
        sample.contentMoved = probeContentMoved
        if TerminalScrollProbe.shared?.tracksTop == true, !sample.rebuilding, sample.decelerating || sample.phase == .reading || scrollView.isTracking {
            sample.topLine = probeTopLine
        }
        // The screen's own account of the frame, for the probe's logs (not on a frame-times-only run).
        if readRows {
            sample.note = String(format: "sb=%d/%d req=%d maxY=%.0f reach=%.1f inset=%.1f stack=%.1f glide=%@ await=%@ presents=%d place=%@",
                                 scrollbar.offset, scrollbar.total, viewportTop, surface.frame.maxY, frameReach,
                                 scrollView.contentInset.bottom, bottomStack.frame.minY,
                                 glide.map { $0.pendingEntry != nil ? "wait" : "run" } ?? "-", followAwaitsPresent ? "y" : "n",
                                 surface.presents, placeDebug)
            placeDebug = ""
        }
        return sample
    }

    /// The vertical scroll indicator's thumb, in the window's coordinates, for a UI test that
    /// puts a finger on it (UIKit moves the page with the thumb then, however fast); nil
    /// before UIKit has laid one out.
    func scrollProbeThumbFrame() -> CGRect? {
        scrollProbeThumb.map { $0.convert($0.bounds, to: nil) }
    }

    /// The view UIKit draws the vertical scroll indicator's thumb in; nil before it has laid one out.
    private var scrollProbeThumb: UIView? {
        let thumbs = scrollView.subviews.filter { String(describing: type(of: $0)).contains("ScrollIndicator") }
        return thumbs.last(where: { $0.frame.height > $0.frame.width })
    }
    #else
    private func measured<T>(_ name: StaticString, _ body: () -> T) -> T { body() }
    private func probeCount(_ name: String) {}
    private func probeNote(_ text: @autoclosure () -> String) {}
    private func probeRebuild(_ step: String, bytes: Int = 0) {}
    private var probeTopRow: String { "" }
    #endif

    /// The launch marks' first typed key and its echo on screen (`LaunchMarks`).
    private var firstEcho = TerminalFirstEcho()

    /// Echo, visible and render latency of this terminal for the `terminal_*` latency surfaces
    /// (OBSERVABILITY.md): a few timestamps per key, nothing allocated, the sink hears only an
    /// echo, a frame or a sampled batch.
    private let latencyMeter = TerminalLatencyMeter()

    #if DEBUG
    /// Rig echo probe and text export (`-CmuxMobileTermProbe`, G-08/G-09).
    private lazy var devProbe: TerminalDevProbe? = TerminalDevProbe.isEnabled
        ? TerminalDevProbe(title: { [weak self] in self?.model.title ?? "" }, text: { [weak self] in self?.surface.screenRows()?.logicalText })
        : nil
    /// `-CmuxMobileTerminalFlickerTrace` (TerminalKeyboardToggleFlickerUITests).
    private var flickerTrace: TerminalFlickerTrace?
    /// `-cmux-mobile-terminal-text-probe`: the rows on screen as `debug.terminal.screenText`; nil without the flag.
    private var textProbe: TerminalTextProbe?
    /// Held stills taken, and the rows of the grid the latest one shows.
    private var freezeCount = 0
    private var freezeRows = 0
    /// The held still is committed (on screen), so a present under it shows nothing.
    private var heldCommitted = false
    #endif

    /// The cursor's distance from the last row when it was last seen.
    private var cursorRowsFromEnd: Int?
    /// Keeps the end from moving up while a TUI redraws below the cursor (termqa D2).
    private var endHold = TerminalEndHold()

    /// The scroll model is setting the offset (not a person).
    private var settingOffset = false
    private var resizeSettle = TerminalResizeSettle()
    private var settleTask: Task<Void, Never>?
    /// Hide Toolbar: the key row's height is 0.
    private var keyRowCollapsed: NSLayoutConstraint!
    /// The composer is closed or hidden: its height is 0.
    private var composerCollapsed: NSLayoutConstraint!
    /// Counts dock reflows: only the last one's completion fades the key row in.
    private var dockReflow = 0
    /// The gap between the key row and the composer: 8 pt while both show,
    /// else 0. Always active (only its constant changes), so the stack's
    /// height stays fully determined.
    private var keyRowGap: NSLayoutConstraint!
    /// The Jump to bottom row's height in the stack: the pill's while it
    /// shows, 0 otherwise.
    private var jumpRowSpace: NSLayoutConstraint!
    /// The pill's own height (its SwiftUI size, the same shown or hidden).
    private var jumpPillHeight: CGFloat = 0
    private var jumpRowShown = false
    /// The stack's 8 pt bottom margin; 0 once Hide Toolbar folds everything.
    private var dockBottomMargin: NSLayoutConstraint!
    /// The docked keyboard's top edge, which the bottom stack rides.
    private var keyboardDock: MobileKeyboardDock!
    /// A pull down on the composer takes the keyboard (`MobileComposerPull`).
    private var composerPull: MobileComposerPull?
    /// Keyboard notifications for `keyboardDock`; the controller lives as
    /// long as its tab, so it hears every one from its creation on.
    private let keyboardTracker = MobileKeyboardFrameTracker()
    /// A drag that began while following the prompt with the keyboard up:
    /// a downward drag dismisses the keyboard and the content stays pinned
    /// to the composer, row for row (SPEC M6).
    private var dragPin = KeyboardDragPin()
    private var dragPinsToComposer: Bool { dragPin.pinning }
    private var pinningDrag = false

    init(model: TerminalModel, chrome: TerminalChrome = .standalone) {
        self.model = model
        self.chrome = chrome
        super.init(nibName: nil, bundle: nil)
        model.controller = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    isolated deinit {
        latencyMeter.flush()
        outputLink?.invalidate()
        hiddenFeed?.cancel()
        followFallback?.invalidate()
        if outputPaused { model.session.setOutputPaused(false) }
    }

    /// The terminal's background: its Mac's terminal theme, else the app default.
    private var terminalBackground: UIColor { surface.hostTheme?.backgroundColor ?? CmuxMobileGhosttyApp.background }
    private var terminalInterfaceStyle: UIUserInterfaceStyle {
        surface.hostTheme?.interfaceStyle ?? CmuxMobileGhosttyApp.interfaceStyle
    }

    /// The Mac sent a new terminal theme: the page around the surface takes its background and look.
    private func terminalThemeDidChange(_ theme: CmuxMobileTerminalTheme) {
        model.hostTheme = theme
        guard isViewLoaded else { return }
        let base = theme.backgroundColor
        view.backgroundColor = base
        overrideUserInterfaceStyle = theme.interfaceStyle
        bottomBacking.backgroundColor = base
        tuiBelowCover.backgroundColor = base
        bottomFade.gradient.colors = [base.withAlphaComponent(0).cgColor, base.cgColor]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        scrollView.setsOwnOffset = { [weak self] in self.map { $0.settingOffset || $0.pinningDrag } ?? false }
        #if DEBUG
        scrollView.onJudged = { [weak self] kept in
            self?.probeNote(kept ? "the gesture went on from the moved offset" : "the gesture set its offset from before the move: the move is carried")
        }
        #endif
        view.backgroundColor = terminalBackground
        // Chrome, glass and the keyboard follow the terminal theme (its Mac's look).
        overrideUserInterfaceStyle = terminalInterfaceStyle
        view.clipsToBounds = true
        // The terminal shows the terminal theme of the Mac its session runs on, live.
        surface.onHostTheme = { [weak self] theme in self?.terminalThemeDidChange(theme) }
        surface.themeMacID = model.hostMacID
        if let theme = surface.hostTheme { model.hostTheme = theme }

        scrollView.delegate = self
        scrollView.contentInsetAdjustmentBehavior = .never
        // The indicator's insets are the whole of its track (`layoutTerminal`): no safe area on top.
        scrollView.automaticallyAdjustsScrollIndicatorInsets = false
        scrollView.keyboardDismissMode = .interactive
        scrollView.alwaysBounceVertical = true
        scrollView.indicatorStyle = .white
        scrollView.backgroundColor = .clear
        // Under TabsKit's bar (`.embedded`) on iOS 27, `topShelf` makes the top one `.automatic`.
        if #available(iOS 26, *) {
            scrollView.topEdgeEffect.style = .soft
            scrollView.bottomEdgeEffect.style = .soft
        }
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)
        scrollView.addSubview(surface)

        tuiClip.clipsToBounds = true
        tuiClip.isHidden = true
        tuiClip.translatesAutoresizingMaskIntoConstraints = false
        tuiHost.translatesAutoresizingMaskIntoConstraints = false
        tuiAreaClip.clipsToBounds = true
        tuiAreaClip.isUserInteractionEnabled = true
        tuiAreaClip.translatesAutoresizingMaskIntoConstraints = false
        tuiClip.addSubview(tuiAreaClip)
        tuiAreaClip.addSubview(tuiHost)
        tuiBelowCover.isUserInteractionEnabled = false
        tuiBelowCover.translatesAutoresizingMaskIntoConstraints = false
        tuiBelowCover.backgroundColor = terminalBackground
        tuiClip.addSubview(tuiBelowCover)
        view.addSubview(tuiClip)
        tuiClip.addGestureRecognizer(tuiHorizontalPan)
        // The top exception: the app's first rows, drawn from the surface's
        // own frame, over the area's top while the keyboard clips it.
        hostGridNote.font = UIFont.preferredFont(forTextStyle: .caption2)
        hostGridNote.adjustsFontForContentSizeCategory = true
        // A Dynamic Type change resizes the note's font: measure the chip and place the note again.
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (screen: TerminalViewController, _: UITraitCollection) in
            screen.applyHostGridNote()
        }
        // The terminal's theme is dark in both appearances: the note's gray
        // is the dark one (the light one is near black on the grid's background).
        hostGridNote.textColor = UIColor.secondaryLabel.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        hostGridNote.lineBreakMode = .byTruncatingTail
        hostGridNote.isHidden = true
        hostGridNote.isUserInteractionEnabled = false
        hostGridNote.isAccessibilityElement = true
        hostGridNote.accessibilityTraits = .staticText
        hostGridNote.accessibilityIdentifier = "terminal.hostGridNote"
        hostGridNote.layer.cornerCurve = .continuous
        // Over the primary screen's rows and the TUI; the dock (added below) covers it.
        view.addSubview(hostGridNote)

        let keyBar = UIHostingController(rootView: TerminalKeyBar(model: model))
        let composer = UIHostingController(rootView: TerminalComposer(model: model))
        let jumpRow = UIHostingController(rootView: TerminalJumpToBottomRow(model: model))
        keyBar.safeAreaRegions = []
        composer.safeAreaRegions = []
        jumpRow.safeAreaRegions = []
        // The terminal is dark in both appearances; so are its key bar and
        // composer (in light mode inside a workspace they drew light glass
        // over the black grid).
        keyBar.overrideUserInterfaceStyle = .dark
        composer.overrideUserInterfaceStyle = .dark
        jumpRow.overrideUserInterfaceStyle = .dark
        // On the stack's own view too: once rows are scrolled under the dock
        // the scroll view's bottom edge effect shows, and from then on the
        // glass over it took the window's look, not its hosting controller's
        // (light appearance: gray keys, composer and pill on the black grid
        // from the first scroll up until the page was left).
        bottomStack.overrideUserInterfaceStyle = .dark
        composer.sizingOptions = [.intrinsicContentSize]
        jumpRow.sizingOptions = [.intrinsicContentSize]
        bottomStack.addSubview(keyBarClip)
        for host in [keyBar as UIViewController, composer, jumpRow] {
            host.view.backgroundColor = .clear
            host.view.translatesAutoresizingMaskIntoConstraints = false
            addChild(host)
            (host === keyBar ? keyBarClip : bottomStack).addSubview(host.view)
            host.didMove(toParent: self)
        }
        keyBarHost = keyBar
        composerHost = composer
        jumpRowHost = jumpRow
        JumpPillRise.set(jumpRow.view, shown: false)
        // Not clipped: the keys' glass lifts past the row on touch. Hide
        // Toolbar folds the row by hiding it, and unfolding fades it in
        // (`dockChanged`), so it never draws over the composer while it grows.
        keyBarClip.clipsToBounds = false
        // A rightward swipe on the key bar scrolls it or moves the joystick;
        // it never swipes back to the workspaces (R4-1).
        NavigationPopExclusion.shared.exclude(keyBarClip)
        keyBarClip.translatesAutoresizingMaskIntoConstraints = false
        bottomStack.translatesAutoresizingMaskIntoConstraints = false
        // The terminal background under the whole bottom chrome, from the
        // composer card's top to the page's bottom: rows scrolled under it are
        // not legible between and below the toolbar pills or at the
        // composer's corners (R1-2). Above the card the soft edge fades.
        // What the page shows of its terminal until the Mac's rows are drawn (its last frame,
        // or its loading mark): over the rows it stands in for and under the dock, so the key row
        // and the composer are whole from the first frame whatever the link does. Over the
        // page (a SwiftUI overlay of the page), a kept frame hid them until the attach.
        let cover = UIHostingController(rootView: TerminalPageCover(model: model, layout: coverLayout))
        cover.safeAreaRegions = []
        cover.sizingOptions = []
        cover.view.backgroundColor = .clear
        cover.view.isUserInteractionEnabled = false
        cover.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(cover)
        view.addSubview(cover.view)
        cover.didMove(toParent: self)
        coverView = cover.view
        coverBottom = cover.view.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -embeddedInsets.bottom)
        NSLayoutConstraint.activate([
            cover.view.topAnchor.constraint(equalTo: view.topAnchor),
            cover.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            cover.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            coverBottom,
        ])
        bottomBacking.backgroundColor = terminalBackground
        bottomBacking.isUserInteractionEnabled = false
        bottomBacking.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomBacking)
        let base = terminalBackground
        bottomFade.gradient.colors = [base.withAlphaComponent(0).cgColor, base.cgColor]
        bottomFade.isUserInteractionEnabled = false
        bottomFade.alpha = 0
        bottomFade.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bottomFade)
        view.addSubview(bottomStack)
        // Made while the tab zoom has the page: the dock comes in as a fade (`zoomDock(_:)`).
        if zoomDock.away || dockReturnsWhenShown { bottomStack.alpha = 0 }
        #if DEBUG
        // UI tests read every page's dock as it is laid out (`-cmux-dock-probe`, TerminalTabDockUITests).
        TerminalDockProbe.register(self)
        #endif
        // The bottom soft edge follows the dock like a system toolbar. On iOS 26 through a shelf
        // behind the dock's rows over the same rect (BottomEdgeShelf), not the dock: glass in a scroll
        // edge container takes the edge's own glass style, which there drew a draft taller than about
        // 70 pt lighter with a bright rim (ComposerTallRimUITests). On iOS 27 the dock is the
        // container (BottomEdgeShelf.isNeeded).
        if #available(iOS 26, *), let edgeShelf = BottomEdgeShelf.bottomEdge(following: bottomStack, of: scrollView) {
            edgeShelf.translatesAutoresizingMaskIntoConstraints = false
            bottomStack.insertSubview(edgeShelf, at: 0)
            NSLayoutConstraint.activate([
                edgeShelf.topAnchor.constraint(equalTo: bottomStack.topAnchor),
                edgeShelf.bottomAnchor.constraint(equalTo: bottomStack.bottomAnchor),
                edgeShelf.leadingAnchor.constraint(equalTo: bottomStack.leadingAnchor),
                edgeShelf.trailingAnchor.constraint(equalTo: bottomStack.trailingAnchor),
            ])
        }

        // The joystick's thumb while dragged, above the key bar's clip.
        let thumb = UIHostingController(rootView: JoystickThumbOverlay(engine: model.joystickEngine))
        thumb.safeAreaRegions = []
        thumb.view.backgroundColor = .clear
        thumb.view.isUserInteractionEnabled = false
        thumb.view.translatesAutoresizingMaskIntoConstraints = false
        thumb.overrideUserInterfaceStyle = .dark
        addChild(thumb)
        view.addSubview(thumb.view)
        thumb.didMove(toParent: self)
        NSLayoutConstraint.activate([
            thumb.view.topAnchor.constraint(equalTo: view.topAnchor),
            thumb.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            thumb.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            thumb.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])

        scrollToBottomButton.configuration?.image = UIImage(systemName: "arrow.down", withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
        scrollToBottomButton.configuration?.cornerStyle = .capsule
        scrollToBottomButton.tintColor = .label
        scrollToBottomButton.accessibilityLabel = "Scroll to bottom"
        scrollToBottomButton.alpha = 0
        scrollToBottomButton.translatesAutoresizingMaskIntoConstraints = false
        scrollToBottomButton.addAction(UIAction { [weak self] _ in self?.scrollToBottom(animated: true) }, for: .primaryActionTriggered)
        // Jump to bottom is a row of the composer card now (Codex QA F3): a
        // button floating over the rows hid the end of the lines under it.
        scrollToBottomButton.isHidden = true
        view.addSubview(scrollToBottomButton)

        // Everything below derives from the keyboard layout guide alone, so
        // the keyboard's own animated layout pass moves the whole stack on the
        // keyboard's curve and timing. No constraint is changed from a
        // keyboard notification (that would commit on another timeline).
        //
        // guide.top is the keyboard's top, or the view's bottom when hidden.
        // Stack bottom = min(guide.top, safe area bottom) - 8. Inside the
        // stack, top to bottom (classic cmux iOS): the Jump to bottom row (0 pt
        // unless scrolled up; its pill and 8 pt), the 28 pt key row, 8 pt, the
        // composer; Hide Toolbar folds both, closing the composer folds it. The
        // page's rows end at the stack's top, so above the Jump to bottom pill.
        func prioritized(_ constraint: NSLayoutConstraint, _ priority: UILayoutPriority) -> NSLayoutConstraint {
            constraint.priority = priority
            return constraint
        }
        tuiHeight = tuiHost.heightAnchor.constraint(equalToConstant: 0)
        switch chrome {
        case .standalone:
            stackRestingLimit = bottomStack.bottomAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.bottomAnchor)
            tuiTop = tuiClip.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor)
        case .embedded:
            stackRestingLimit = bottomStack.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor)
            tuiTop = tuiClip.topAnchor.constraint(equalTo: view.topAnchor)
            topShelf.scrollView = scrollView
            topShelf.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(topShelf)
        }
        // The stack rides the keyboard only while the keyboard is docked at
        // the bottom (`MobileKeyboardDock`). With a hardware keyboard the
        // system guide can report a 0-wide, 44 pt frame near the top (172 pt on
        // iPhone 17 Pro): pinned to it, the composer and key bar jumped to the
        // top of the page and the terminal went blank. On the iOS 27
        // simulator it can also stay at the bottom under a docked keyboard
        // (after a rotation the keyboard covered the dock). Away from the
        // bottom the stack rests at the chrome's line instead.
        keyboardDock = MobileKeyboardDock(view: view, usesBottomSafeArea: false, keyboard: keyboardTracker)
        // A back swipe carried the page away with its keyboard and the hold ended with the keyboard
        // gone (the pop finished, or the keyboard did not come back): as after a hide UIKit never posted.
        keyboardDock.onPopHoldReleased = { [weak self] in
            guard let self, !self.keyboardTracker.isShown else { return }
            self.keyboardDropped()
        }
        keyboardDock.trackInteractiveDismissal(of: scrollView)
        // A pull down on the composer takes the keyboard with the finger, as a pull on the terminal
        // does (`MobileComposerPull`); before, it moved nothing. Not the key bar: its joystick takes
        // downward drags as arrow keys.
        let pull = MobileComposerPull(bar: composer.view, paddingView: view)
        keyboardDock.trackInteractiveDismissal(of: pull.driver)
        composerPull = pull
        let guide = keyboardDock.guide
        keyRowCollapsed = keyBarClip.heightAnchor.constraint(equalToConstant: 0)
        composerCollapsed = composer.view.heightAnchor.constraint(equalToConstant: 0)
        keyRowGap = composer.view.topAnchor.constraint(equalTo: keyBarClip.bottomAnchor, constant: TerminalDockMetrics.keyRowGap)
        dockBottomMargin = composer.view.bottomAnchor.constraint(equalTo: bottomStack.bottomAnchor, constant: -8)
        jumpRowSpace = keyBarClip.topAnchor.constraint(equalTo: bottomStack.topAnchor)
        NSLayoutConstraint.activate([
            bottomStack.bottomAnchor.constraint(lessThanOrEqualTo: guide.topAnchor),
            prioritized(bottomStack.bottomAnchor.constraint(equalTo: guide.topAnchor), .defaultHigh),
        ])
        // Physical edges: the side insets are the screen's left and right ones.
        bandLeft = [scrollView, tuiClip, bottomStack].map {
            $0.leftAnchor.constraint(equalTo: view.leftAnchor, constant: embeddedInsets.left)
        }
        bandRight = [scrollView, tuiClip, bottomStack].map {
            $0.rightAnchor.constraint(equalTo: view.rightAnchor, constant: -embeddedInsets.right)
        }
        NSLayoutConstraint.activate(bandLeft + bandRight)
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            bottomBacking.topAnchor.constraint(equalTo: bottomStack.topAnchor),
            bottomFade.bottomAnchor.constraint(equalTo: bottomStack.topAnchor),
            bottomFade.heightAnchor.constraint(equalToConstant: 24),
            bottomFade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomFade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomBacking.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomBacking.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomBacking.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stackRestingLimit,
            // Rest on the chrome's line when nothing pins the stack higher.
            prioritized(bottomStack.bottomAnchor.constraint(equalTo: view.bottomAnchor), .defaultLow),
            // The pill keeps its own height above the key row, shown or not;
            // the stack's top is `jumpRowSpace` above the key row: the pill's
            // height while it shows, 0 otherwise (the hidden pill then sits
            // over the page's last rows, outside the stack, at alpha 0).
            jumpRow.view.bottomAnchor.constraint(equalTo: keyBarClip.topAnchor),
            jumpRow.view.leadingAnchor.constraint(equalTo: bottomStack.leadingAnchor),
            jumpRow.view.trailingAnchor.constraint(equalTo: bottomStack.trailingAnchor),
            jumpRowSpace,
            keyBarClip.leadingAnchor.constraint(equalTo: bottomStack.leadingAnchor),
            keyBarClip.trailingAnchor.constraint(equalTo: bottomStack.trailingAnchor),
            prioritized(keyBarClip.heightAnchor.constraint(equalToConstant: TerminalDockMetrics.keyRowHeight), .defaultHigh),
            keyBar.view.topAnchor.constraint(equalTo: keyBarClip.topAnchor),
            keyBar.view.leadingAnchor.constraint(equalTo: keyBarClip.leadingAnchor),
            keyBar.view.trailingAnchor.constraint(equalTo: keyBarClip.trailingAnchor),
            keyBar.view.heightAnchor.constraint(equalToConstant: TerminalDockMetrics.keyRowHeight),
            keyRowGap,
            composer.view.leadingAnchor.constraint(equalTo: bottomStack.leadingAnchor),
            composer.view.trailingAnchor.constraint(equalTo: bottomStack.trailingAnchor),
            dockBottomMargin,

            tuiTop,
            tuiClip.bottomAnchor.constraint(equalTo: bottomStack.topAnchor),
            // Bottom-pinned: the grid's bottom rides the composer stack inside
            // the keyboard's animation and its top is clipped until the app's
            // redraw at the new rows arrives (`TerminalGridSizing`).
            tuiHost.bottomAnchor.constraint(equalTo: tuiClip.bottomAnchor),
            tuiHost.leadingAnchor.constraint(equalTo: tuiClip.leadingAnchor, constant: Self.sidePadding),
            tuiHost.trailingAnchor.constraint(equalTo: tuiClip.trailingAnchor, constant: -Self.sidePadding),
            tuiHeight,
            tuiAreaClip.topAnchor.constraint(equalTo: tuiHost.topAnchor),
            tuiAreaClip.bottomAnchor.constraint(equalTo: tuiHost.bottomAnchor),
            tuiAreaClip.leadingAnchor.constraint(equalTo: tuiClip.leadingAnchor),
            tuiAreaClip.trailingAnchor.constraint(equalTo: tuiClip.trailingAnchor),
            tuiBelowCover.topAnchor.constraint(equalTo: tuiHost.bottomAnchor),
            tuiBelowCover.leadingAnchor.constraint(equalTo: tuiClip.leadingAnchor),
            tuiBelowCover.trailingAnchor.constraint(equalTo: tuiClip.trailingAnchor),
            // As tall as the page, clipped by `tuiClip`: tied to the clip's
            // bottom, a host taller than the clip (a shell's keyboard-down
            // rows with the keyboard up) pushed the clip, and the composer
            // under it, down outside the keyboard's animation.
            tuiBelowCover.heightAnchor.constraint(equalTo: view.heightAnchor),

            scrollToBottomButton.trailingAnchor.constraint(equalTo: bottomStack.trailingAnchor, constant: -16),
            scrollToBottomButton.bottomAnchor.constraint(equalTo: bottomStack.topAnchor, constant: -10),
            scrollToBottomButton.widthAnchor.constraint(equalToConstant: 40),
            scrollToBottomButton.heightAnchor.constraint(equalToConstant: 40),
        ])
        if chrome == .embedded {
            NSLayoutConstraint.activate([
                topShelf.topAnchor.constraint(equalTo: view.topAnchor),
                topShelf.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                topShelf.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                topShelf.bottomAnchor.constraint(equalTo: tuiClip.topAnchor),
            ])
        }

        let tap = UITapGestureRecognizer(target: self, action: #selector(shellTapped(_:)))
        tap.delegate = self
        shellTap = tap
        scrollView.addGestureRecognizer(tap)
        tuiClip.addGestureRecognizer(tuiTap)
        // The model may already have a closed or hidden composer (a page rebuilt for it).
        dockChanged()
        installSelection()
        installFind()
        installCopyMode()
        installTUIScroll()

        surface.configurePasteControlTarget()
        surface.onInput = { [weak self] data in
            #if DEBUG
            self?.devProbe?.sent(data)
            #endif
            guard let self else { return }
            // A refusal comes back as `.inputNotSent` from inside `send`.
            inputRefused = false
            // Only what the person typed, pressed or pasted is a key (Leo,
            // 2026-11-14: "all I did was navigate away and then it showed
            // this, but I didn't type anything"). A scroll's wheel reports, a
            // tap's click report, a key release and Ghostty's replies to
            // terminal queries go only while attached and never make the
            // "Keys typed while your Mac was unreachable" notice.
            if surface.isEncodingUserInput {
                model.session.send(data)
                // A key the session took and the Mac will answer (not refused, not held for a reattach).
                if model.connectionState.isAttached, !inputRefused { latencyMeter.keyTyped() }
                // The launch marks' key: one the session took (not refused, not held for a
                // reattach), in the one terminal whose echo is then tracked (the marks are per process).
                if model.connectionState.isAttached, !inputRefused, !LaunchMarks.shared.has("terminal_key_sent"),
                   firstEcho.sent(data) {
                    LaunchMarks.shared.mark("terminal_key_sent")
                }
            } else {
                model.session.sendReply(data)
                // A scroll or a tap is still the person's: this phone is the active device.
                if surface.isPerformingInput { model.session.noteInteraction() }
            }
        }
        // Held for a reattach (or a first attach still coming) is not sent:
        // the echo may never come, so nothing is predicted for it.
        surface.inputGoesOut = { [weak self] in
            guard let self else { return false }
            return model.connectionState.isAttached && !inputRefused
        }
        // Every input path (keyboard, key bar, paste) goes through the surface's `perform`: typing
        // brings the prompt into view, like Terminal. (A composer draft the Mac pastes itself does
        // not: `TerminalModel.send` asks for it.)
        surface.onUserInput = { [weak self] in
            guard let self else { return }
            // Keys, pastes and the composer can use up or reset a sticky
            // modifier: the key row shows what is left.
            if self.model.sticky != self.surface.input.sticky { self.model.sticky = self.surface.input.sticky }
            self.revealCursorForInput()
        }
        surface.onEvent = { [weak self] event in self?.surfaceEvent(event) }
        surface.onShownChange = { [weak self] shown in self?.pageShownChanged(shown) }
        // Output that waited for the surface's first size goes now (`pumpOutput`).
        surface.onFirstSize = { [weak self] in self?.scheduleOutput() }
        surface.onPresent = { [weak self] in
            guard let self else { return }
            self.measured("present") { self.surfacePresented() }
            #if DEBUG
            self.textProbe?.drawn()
            #endif
        }
        surface.onFocusChange = { [weak self] focused in
            guard let self else { return }
            self.model.surfaceFocused = focused
            // Redraw at once: a focus change can come with a new composer
            // height and the frame must follow it (Codex QA F4).
            self.surface.drawNow()
            self.inputFocusChanged()
            // Direct typing stays the keyboard target in TUI mode after the keyboard hides.
            self.model.directTyping = focused || self.model.isTUI
        }
        surface.onStickyChange = { [weak self] sticky in self?.model.sticky = sticky }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardWillShow(_:)), name: UIResponder.keyboardWillShowNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardWillHide(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardDidShow(_:)), name: UIResponder.keyboardDidShowNotification, object: nil)
        center.addObserver(self, selector: #selector(keyboardDidHide(_:)), name: UIResponder.keyboardDidHideNotification, object: nil)
        // A keyboard that went with no hide notification (while the app was in
        // the background) is forgotten by the tracker: settle as after a hide.
        keyboardTracker.subscribeToDrops(self) { [weak self] in self?.keyboardDropped() }
        #if DEBUG
        if TerminalFlickerTrace.isRequested {
            flickerTrace = TerminalFlickerTrace(host: view) { [weak self] in self?.flickerSample() }
        }
        textProbe = TerminalTextProbe.make(host: view) { [weak self] in self?.surface.activeAreaText() }
        textProbe?.drawn()
        #endif
    }

    #if DEBUG
    /// The page as drawn this frame, for `TerminalFlickerTrace`.
    private func flickerSample() -> TerminalFlickerTrace.Sample? {
        guard cell.height > 0 else { return nil }
        // Sampled after UIKit's commit: a still up now is on screen.
        if freezeView != nil { heldCommitted = true }
        let probe = MobileKeyboardProbe()
        var sample = TerminalFlickerTrace.Sample(demo: model.demoNote, isTUI: model.isTUI, held: freezeView != nil,
                                                 stackTop: probe.onScreen(bottomStack, in: view).minY, resizes: model.ptyResizesSent,
                                                 surfaceSize: surface.bounds.size)
        if model.isTUI {
            let rows = appliedHostRows ?? model.session.remoteRows ?? tuiRows
            sample.gridTop = probe.onScreen(surface, in: view).minY + surface.gridPadding.y
            sample.gridRows = rows
            sample.pageRows = tuiRows
            sample.heldAreaRows = tuiGridHold.heldRows ?? 0
            sample.areaInset = tuiKeyboardLift
            sample.sentRows = claimedTUIRows ?? 0
            sample.coverTop = probe.onScreen(tuiBelowCover, in: view).minY
            sample.areaTop = probe.onScreen(tuiHost, in: view).minY
            sample.areaClips = tuiHost.clipsToBounds || tuiHost.superview?.clipsToBounds == true
            sample.heldRows = freezeRows
            sample.heldID = freezeCount
            sample.clipTop = probe.onScreen(tuiClip, in: view).minY
            sample.cellHeight = cell.height
            sample.noteShown = !hostGridNote.isHidden
            sample.nonBlankRows = surface.activeAreaText().map { TerminalHeldFrame.nonBlankRows(in: $0, limit: rows) } ?? 0
            if let held = freezeView {
                // The still itself (in its cover, for an area still).
                let still = held.superview === view ? held : (held.subviews.first ?? held)
                let drawn = probe.onScreen(still, in: view)
                sample.heldTop = drawn.minY
                sample.heldBottom = drawn.maxY
                sample.heldIsArea = held.superview !== view
            }
        } else {
            let frame = probe.onScreen(scrollView, in: view)
            let bounds = (scrollView.layer.presentation() ?? scrollView.layer).bounds
            sample.contentBottom = frame.minY + scrollView.contentSize.height - bounds.minY
            sample.legibleBlank = legibleRowsBlank
            sample.cellHeight = cell.height
            sample.offsetModel = scrollView.contentOffset.y
            sample.offsetDrawn = bounds.minY
            sample.insetBottom = scrollView.contentInset.bottom
            let drawn = probe.onScreen(surface, in: view)
            sample.surfaceTop = drawn.minY
            sample.surfaceBottom = drawn.maxY
            sample.following = following
            sample.legibleTop = frame.minY + scrollView.contentInset.top
            sample.contentHeight = scrollView.contentSize.height
        }
        return sample
    }
    #endif

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        registerEdgeEffectScrollView()
    }

    override func viewIsAppearing(_ animated: Bool) {
        super.viewIsAppearing(animated)
        #if DEBUG
        startLiveProbeIfAsked()
        #endif
        registerEdgeEffectScrollView()
        // The first still of a launch finds its image context made (`TerminalPresentedCopy.warm`).
        TerminalPresentedCopy.warm()
        if dockReturnsWhenShown { fadeDock() }
        #if DEBUG
        frameLog.start()
        TerminalDockProbe.install(in: view.window)
        TerminalLinkDemo.start(on: self)
        #endif
        startBlankWatch()
        // Back on screen (a tab switch, the grid): output that arrived while
        // the page was away was laid out against stale geometry. Recompute
        // the document and, when following, rest the last row above the
        // composer on the first frame (Codex QA F8).
        // The keyboard may have come or gone while the page was away; a
        // keyboard on record that nothing owns now is gone (no inset for it).
        keyboardTracker.dropKeyboardWithoutOwner()
        view.setNeedsLayout()
        view.layoutIfNeeded()
        outputSinceProbe = true
        updateDocument()
        applyScroll()
    }

    /// The only place the content offset is set (besides UIKit's own drags,
    /// decelerations and the keyboard-drag pin): the scroll model's target
    /// for the document and insets as they are now. Called after layout and
    /// after each processed output batch, so at most once per display frame.
    private func applyScroll(fromOutput: Bool = false) {
        defer { readerHoldMayEnd() }
        if placingRebuild { return }
        // A deceleration stopped by a touch that never became a drag ends no
        // gesture: settle it here.
        if scroll.isInteracting, !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating,
           fling == nil, glide == nil, !dragPinsToComposer, !model.isTUI, cell.height > 0 {
            scroll.settled(offsetY: scrollView.contentOffset.y, bottomOffsetY: maxOffsetY, layout: document, rowHeight: cell.height)
            #if DEBUG
            sizingLog.notice("scroll: settled by applyScroll -> \(String(describing: self.scroll.state), privacy: .public)")
            #endif
        }
        // The frame of rows from before the finger is on screen: the page goes with it.
        let owedMove = owesFollowMove && freezeView == nil && targetCovered(maxOffsetY)
        // UIKit (or Jump to bottom's glide) is moving the page: leave it alone.
        if scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating, !dragPinsToComposer, !owedMove { return }
        if glide != nil { return }
        guard !model.isTUI, cell.height > 0,
              let target = scroll.target(layout: document, rowHeight: cell.height, topInset: scrollView.contentInset.top,
                                         bottomOffsetY: maxOffsetY) else { return }
        // Following new output: the page moves when Ghostty's frame with the
        // new rows is presented (surfacePresented), in the same transaction.
        // Moved earlier, the old frame showed shifted up for one frame
        // (termqa round 2: a one-frame jump of 2 rows while Codex streamed).
        if fromOutput, !owedMove, scroll.isFollowing, target > scrollView.contentOffset.y + 0.5,
           presentedTop != scrollbar.offset, freezeView == nil {
            awaitFrame(ticks: 2)
            updateViewport(visibleMinY: scrollView.contentOffset.y)
            return
        }
        // A move whose rows the frame on screen does not all show (Jump to
        // bottom, a restore, a prune's renumbering) keeps the last good frame
        // and waits for the frame that does; moved at once, the page was
        // black for a frame (V5-1; V8 claim 1a: also a target partly in the
        // frame, and the fallback's forced move under fast output).
        if Self.jumpAwaitsFrame, !forceScroll, freezeView == nil, abs(scrollView.contentOffset.y - target) > 0.5,
           !targetCovered(target) {
            // The frame just placed is the only one there is: when it no
            // longer covers the page (it replaced the reader's frame), the
            // page shows its rows nearest the target meanwhile (qa11
            // wt-fling-b: the page waited at the reader's rows, black).
            if let document, let y = TerminalScrollGate.interimOffset(
                frame: surface.frame.minY..<surface.frame.maxY, document: 0..<document.contentHeight(cellHeight: cell.height),
                current: scrollView.contentOffset.y, target: target, viewport: legibleHeight),
               abs(y - scrollView.contentOffset.y) > 0.5 {
                settingOffset = true
                scrollView.contentOffset.y = y
                settingOffset = false
                updateBottomFade()
            }
            awaitFrame(ticks: 6)
            updateViewport(visibleMinY: target)
            return
        }
        forceScroll = false
        followAwaitsPresent = false
        awaitStarted = nil
        if abs(scrollView.contentOffset.y - target) > 0.5 {
            settingOffset = true
            scrollView.contentOffset.y = target
            settingOffset = false
        }
        updateViewport(visibleMinY: scrollView.contentOffset.y)
        updateBottomFade()
        #if DEBUG
        logPin()
        #endif
        placeScrollButton()
    }

    /// The navigation bar reads its scroll edge effect from the top view
    /// controller's content scroll view; SwiftUI's hosting controller is that
    /// controller, so it is told about this scroll view.
    private func registerEdgeEffectScrollView() {
        // Embedded: TabsKit's page is not a navigation controller's content;
        // the edge containers above are registered on the scroll view directly.
        guard chrome == .standalone else { return }
        var candidate: UIViewController? = self
        while let current = candidate {
            current.setContentScrollView(scrollView, for: .top)
            current.setContentScrollView(scrollView, for: .bottom)
            if current.parent is UINavigationController { break }
            candidate = current.parent
        }
    }

    /// Embedded: the chrome over the page changed (rotation, first layout), or the screen's side
    /// insets did (iPhone Duo's vertical bar): the grid is measured again between them.
    func setEmbeddedInsets(_ insets: UIEdgeInsets) {
        guard chrome == .embedded, insets != embeddedInsets else { return }
        embeddedInsets = insets
        for constraint in bandLeft where constraint.constant != insets.left { constraint.constant = insets.left }
        for constraint in bandRight where constraint.constant != -insets.right { constraint.constant = -insets.right }
        tuiTop.constant = insets.top
        // The composer rests 8 pt above the toolbar capsule, like a tab
        // accessory; the 8 pt below the (hidden) key bar are inside the stack.
        stackRestingLimit.constant = -(insets.bottom - 8)
        // The cover ends where the page's chrome begins, as the page's overlay did.
        coverBottom?.constant = -insets.bottom
        view.setNeedsLayout()
    }

    /// The tab grid's card shape (its height over its width): the card's text held over the page
    /// shows the rows the card showed (`TerminalCardTextHold`).
    func setCardAspect(_ aspect: CGFloat) {
        if coverLayout.cardAspect != aspect { coverLayout.cardAspect = aspect }
    }

    /// Top of the content area (under the navigation bar or the status bar).
    private var chromeTop: CGFloat {
        chrome == .embedded ? embeddedInsets.top : view.safeAreaInsets.top
    }

    /// A size the layout measured goes to the Mac only once it held for a
    /// moment (`TerminalResizeSettle`): each resize resets the mirror, and an
    /// inline TUI redraws its transcript.
    private func measuredGrid(columns: Int, rows: Int) {
        // Before the attach too: the size the session keeps goes out with the
        // attach, so a transient one (the grid's zoom animation measured 44
        // and 43 rows for a 42-row page) is held like any other. Sent at once,
        // the attach carried it and the settled size followed: two resets
        // and replays for one tab open (termqa D9). The first size as well:
        // the session starts with it (`startSession`).
        switch resizeSettle.measured(.init(columns: columns, rows: rows)) {
        case .wait:
            settleTask?.cancel()
            settleTask = Task { @MainActor [weak self] in
                try? await ContinuousClock().sleep(for: TerminalResizeSettle.settle)
                guard let self, !Task.isCancelled, let size = self.resizeSettle.settled() else { return }
                self.sendResize(size, why: self.started ? "settled" : "first")
                self.startSession()
            }
        case .nothing:
            if resizeSettle.pending == nil { settleTask?.cancel() }
        }
    }

    /// No answer within `TerminalTUIGridHold.cap` (the Mac kept its grid):
    /// the area shows the page's rows.
    private func armGridHoldExpiry() {
        tuiGridHoldExpiry?.cancel()
        tuiGridHoldExpiry = nil
        guard tuiGridHold.heldRows != nil else { return }
        tuiGridHoldExpiry = Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(for: TerminalTUIGridHold.cap)
            guard let self, !Task.isCancelled, self.tuiGridHold.heldRows != nil else { return }
            sizingLog.notice("grid hold expired: no replay at \(self.tuiRows, privacy: .public) rows")
            if self.freezeView != nil, self.model.isTUI {
                // Under a held still: the area changes when the still goes.
                self.endGridHold(layout: false)
                self.areaSwapPending = true
            } else {
                self.endGridHold(layout: true)
            }
        }
    }

    /// The rows last sent for a full-screen app (the claim a replay answers).
    private var claimedTUIRows: Int?

    private func gridReplayed() {
        // The held frame is up: the area changes when it goes (`unfreeze`).
        if freezeView != nil, model.isTUI {
            areaSwapPending = true
            return
        }
        swapArea()
    }

    /// The area takes the rows of the replay just parsed (or keeps the
    /// replay's grid while the page's own claim is still on its way).
    private func swapArea() {
        areaSwapPending = false
        let held = tuiGridHold.heldRows
        let shown = appliedHostRows ?? model.session.remoteRows
        let pending = resizeSettle.pending?.rows == tuiRows || (claimedTUIRows == tuiRows && shown != tuiRows)
        tuiGridHold.replayed(rows: shown, page: tuiRows, claimPending: model.isTUI && pending)
        if tuiGridHold.heldRows == nil {
            tuiGridHoldExpiry?.cancel()
            tuiGridHoldExpiry = nil
        } else if tuiGridHold.heldRows != held {
            armGridHoldExpiry()
        }
        let areaHeight = CGFloat(tuiGridHold.rows(page: tuiRows)) * cell.height
        if tuiGridHold.heldRows != held || (cell.height > 0 && tuiHeight.constant != areaHeight) {
            relayoutTUIArea()
        }
        if let started = redrawWaitStarted, tuiGridHold.heldRows == nil, shown == tuiRows {
            redrawWaitStarted = nil
            let ms = Int((CACurrentMediaTime() - started) * 1000)
            model.keyboardRedrawMs.append(ms)
            sizingLog.notice("keyboard redraw: the app's grid at \(self.tuiRows, privacy: .public) rows is on screen \(ms, privacy: .public) ms after the keyboard stopped")
        }
    }

    /// The TUI area: the held grid's rows, else the page's, on the composer
    /// stack (bottom-pinned).
    private func applyTUIAreaHeight(cellHeight: CGFloat) {
        let areaHeight = CGFloat(tuiGridHold.rows(page: tuiRows)) * cellHeight
        if tuiHeight.constant != areaHeight { tuiHeight.constant = areaHeight }
    }

    /// The hold changed outside a layout pass: the area takes its height in
    /// this pass. Set from `layoutTerminal` (inside `viewDidLayoutSubviews`),
    /// the constraint only moved the area in the next display frame, one
    /// frame after the held frame went (the grid hung from the toolbar for a
    /// frame).
    private func relayoutTUIArea() {
        if cell.height > 0 { applyTUIAreaHeight(cellHeight: cell.height) }
        view.setNeedsLayout()
        view.layoutIfNeeded()
        // tuiHost is laid out by tuiClip, after the page's own pass (#42422).
        tuiClip.layoutIfNeeded()
    }

    /// Sizes sent for a full-screen app and not answered yet, oldest first.
    /// The Mac answers every resize, in order (a grid change, a mirror reset
    /// and a replay); while a newer one is out, an answer is for a size the
    /// page no longer wants. Only the newest answer is drawn: a toggle the
    /// person took back (show, then hide before the Mac answered) swaps the
    /// grid 0 times, a double toggle once.
    private var claimsInFlight: [(size: TerminalResizeSettle.Size, at: CFTimeInterval)] = []

    /// Claims older than a round trip's cap get no answer (the Mac kept its
    /// grid, or the link changed).
    private func pruneClaims() {
        let now = CACurrentMediaTime()
        let cap = TerminalTUIGridHold.capSeconds
        claimsInFlight.removeAll { now - $0.at > cap }
    }

    /// The Mac's grid `size` arrived: it answers the oldest claim of that
    /// size, and is stale when a newer claim is still out.
    private func answerIsStale(_ size: TerminalResizeSettle.Size) -> Bool {
        pruneClaims()
        guard model.isTUI, let index = claimsInFlight.firstIndex(where: { $0.size == size }) else { return false }
        claimsInFlight.removeFirst(index + 1)
        return !claimsInFlight.isEmpty
    }

    /// The newest answer is still out for a full-screen app: a held still
    /// stays up until it is drawn (an older answer fed meanwhile is never
    /// shown).
    private var newestAnswerAwaited: Bool {
        guard model.isTUI else { return false }
        pruneClaims()
        return !claimsInFlight.isEmpty
    }

    /// A stale answer waits at most a round trip's cap for the newest one.
    private func armStaleAnswerExpiry() {
        staleAnswerExpiry?.cancel()
        staleAnswerExpiry = Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(for: TerminalTUIGridHold.cap)
            guard let self, !Task.isCancelled, self.output.nextHostGridIsStale || !self.claimsInFlight.isEmpty else { return }
            sizingLog.notice("the newest answer did not come: queued answers go to the screen")
            self.claimsInFlight.removeAll()
            // Only the last answer queued is drawn: the replay gate counts
            // the replay after the last reset, and the older ones' resets
            // would end it early.
            let queuedBefore = self.output.pendingBytes
            self.output.keepLastStaleAnswer()
            self.latencyMeter.dropped(bytes: queuedBefore - self.output.pendingBytes)
            self.replayGate.dropped(queuedBefore - self.output.pendingBytes)
            self.output.clearStale()
            self.scheduleOutput()
            if self.freezeView != nil, self.model.isTUI, self.heldFrameMayGo() { self.unfreeze() }
        }
    }
    private var staleAnswerExpiry: Task<Void, Never>?

    private func endGridHold(layout: Bool) {
        tuiGridHoldExpiry?.cancel()
        tuiGridHoldExpiry = nil
        guard tuiGridHold.heldRows != nil else { return }
        tuiGridHold.release()
        guard layout else { return }
        relayoutTUIArea()
    }

    private func sendResize(_ size: TerminalResizeSettle.Size, why: String) {
        sizingLog.notice("resize \(size.columns, privacy: .public)x\(size.rows, privacy: .public) cause=\(why, privacy: .public)\(self.model.isTUI ? "-tui" : "", privacy: .public) attached=\(self.model.connectionState.isAttached, privacy: .public) (TUI \(self.model.isTUI, privacy: .public))")
        model.session.resize(columns: size.columns, rows: size.rows)
        model.ptyResizesSent += 1
        #if DEBUG
        debugSends.append("\(why)\(size.columns)x\(size.rows)")
        if debugSends.count > 12 { debugSends.removeFirst(debugSends.count - 12) }
        #endif
        if size != sentGrid {
            sentGridBefore = sentGrid
            sentGrid = size
        }
        claimedTUIRows = size.rows
        if model.isTUI, why != "first" {
            // Answers still queued answer an older size now.
            pruneClaims()
            output.markGridsStale()
            claimsInFlight.append((size, CACurrentMediaTime()))
            // The Mac may keep its grid and not answer: the wait ends.
            armStaleAnswerExpiry()
        }
        // The answer to this claim is a round trip away from now.
        if tuiGridHold.heldRows != nil { armGridHoldExpiry() }
    }

    /// The stack's top with the keyboard down and the composer at its one-line
    /// height: the rows never follow the composer's transient rows (Jump to
    /// bottom, attachments, a long draft).
    private var restingStackTop: CGFloat {
        restingComposerBottom - TerminalDockMetrics().restingStackHeight(lineHeight: bodyLineHeight, visibility: dock)
    }

    /// How far the soft keyboard holds the stack above its resting place
    /// (0 with the keyboard down). Read in a layout pass: the stack's frame
    /// is the keyboard's end, not a frame of its animation.
    private var keyboardRise: CGFloat {
        max(0, restingComposerBottom + 8 - bottomStack.frame.maxY)
    }

    private var restingComposerHeight: CGFloat {
        dock.showsComposer ? TerminalDockMetrics().restingComposerHeight(lineHeight: bodyLineHeight) : 0
    }

    private var bodyLineHeight: CGFloat { UIFont.preferredFont(forTextStyle: .body).lineHeight }

    /// How much taller the composer card is now than at rest.
    /// The composer card's SwiftUI height changed (V6-1): the hosting view's
    /// size is measured again, and the page's insets follow in this pass.
    func composerCardHeightChanged(_ height: CGFloat) {
        guard let host = composerHost else { return }
        host.view.invalidateIntrinsicContentSize()
        host.view.setNeedsLayout()
        view.setNeedsLayout()
        view.layoutIfNeeded()
        applyScroll()
    }

    /// The Jump to bottom pill's SwiftUI height (measured once, and again
    /// with the text size): the row it takes while it shows.
    func jumpRowHeightChanged(_ height: CGFloat) {
        jumpPillHeight = height
        layoutJumpRow()
    }

    /// The pill shows or hides (`TerminalJumpToBottomRow`): it rises or goes
    /// (`JumpPillRise`), the stack gives it its row or takes it back, and the
    /// page's insets follow in this pass, like the composer card's. The pill
    /// is built, laid out and drawn from the page's first layout, so a show
    /// builds nothing (the first one took 36 to 46 ms of a drag's frames on a
    /// 120 Hz iPhone while SwiftUI built the pill here).
    func jumpRowShows(_ shows: Bool) {
        setJumpPill(shown: shows)
        layoutJumpRow()
    }

    private func setJumpPill(shown: Bool) {
        guard shown != jumpRowShown, let pill = jumpRowHost?.view else { return }
        jumpRowShown = shown
        JumpPillRise.set(pill, shown: shown)
    }

    private func layoutJumpRow() {
        guard jumpRowSpace != nil else { return }
        #if DEBUG
        let start = CACurrentMediaTime(), before = jumpRowSpace.constant
        defer {
            if jumpRowSpace.constant != before {
                let ms = String(format: "%.1f", (CACurrentMediaTime() - start) * 1000)
                sizingLog.notice("jump row: \(Int(self.jumpRowSpace.constant), privacy: .public) pt laid out in \(ms, privacy: .public) ms")
            }
        }
        #endif
        measured("jump-row") {
            setJumpRowSpace()
            updateBottomBacking()
            applyScroll()
        }
    }

    private func setJumpRowSpace() {
        let space = jumpRowShown ? jumpPillHeight : 0
        guard jumpRowSpace.constant != space else { return }
        jumpRowSpace.constant = space
        view.layoutIfNeeded()
    }

    private var jumpRowHeight: CGFloat { jumpRowSpace?.constant ?? 0 }

    /// The solid background under the stack shows while any row of it does:
    /// the key row, the composer, or the Jump to bottom pill (with Hide
    /// Toolbar on, the pill alone; without it the scrolled rows drew under the
    /// pill's glass, CMUX-10 review).
    private func updateBottomBacking() {
        bottomBacking.isHidden = !dock.showsKeyRow && !dock.showsComposer && jumpRowHeight == 0
    }

    private var composerGrowth: CGFloat {
        dock.showsComposer ? max(0, composerHost.view.bounds.height - restingComposerHeight) : 0
    }

    /// The stack's last row's bottom (the composer's, or the key row's while
    /// it is closed) with the keyboard down.
    private var restingComposerBottom: CGFloat {
        switch chrome {
        case .standalone: view.bounds.height - view.safeAreaInsets.bottom - 8
        case .embedded: view.bounds.height - embeddedInsets.bottom
        }
    }

    /// A still of the page for the tab grid (the render server's copy of
    /// what is on screen, so the Metal surface is included). Cheap: no
    /// second Ghostty surface; taken when the grid opens or the page leaves.
    /// The tab zoom took the page or gave it back (`TerminalZoomDock`): the dock fades out as
    /// the page starts to shrink into its card, whose still has no dock, and in as it starts to
    /// grow. A fade on the render server: no frame of the zoom waits for it. A page in no window
    /// (its card's still zooms in its place, or it is kept unseen) loses its dock at once and
    /// gets it back as a fade when it is shown (`viewIsAppearing`), not whole in the frame the
    /// page takes its card's place.
    func zoomDock(_ event: TerminalZoomDock.Event) {
        if zoomDock.take(event) {
            guard isViewLoaded, view.window != nil else {
                dockReturnsWhenShown = !zoomDock.away
                if isViewLoaded { bottomStack.alpha = 0 }
                return
            }
            fadeDock()
        } else if event == .takesInput, dockReturnsWhenShown, isViewLoaded, view.window != nil {
            // A settled page has its dock, whatever became of its appearance.
            fadeDock()
        }
    }

    private func fadeDock() {
        dockReturnsWhenShown = false
        let alpha: CGFloat = zoomDock.away ? 0 : 1
        UIView.animate(withDuration: TerminalZoomDock.fade(away: zoomDock.away), delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction, .curveEaseOut]) {
            self.bottomStack.alpha = alpha
        }
    }

    func snapshot(hidingCursor: Bool = false) -> UIImage? {
        capture(hidingCursor: hidingCursor)?.render()
    }

    /// The frame for the next cold launch, taken on the main thread and
    /// rendered off it (V8 claim 7: the render on the main thread was a
    /// 150-214 ms frame every ~15 s while output streamed). What the main
    /// thread still spends is the frame log's work (`frame-save`).
    func captureForSaving() -> TerminalPageCapture? {
        probeCount("frame-save")
        return measured("frame-save") { capture(hidingCursor: true) }
    }

    /// What a still needs from the main thread: the presented frame's rows
    /// on the page (below the top inset, above the composer card) copied out
    /// of Ghostty's surface (`TerminalPageCapture.render` composes them on
    /// any thread). The page's chrome is not part of a still
    /// (`TerminalStillPlan`; qa11: the composer drawn across a card's middle).
    func capture(hidingCursor: Bool) -> TerminalPageCapture? {
        guard view.window != nil, view.bounds.width > 0 else { return nil }
        // The frame kept for a cold launch has no cursor: it is not where
        // typing goes until the live screen is back (R3-4). The glyph under
        // it stays (V8 claim 8).
        let cursor = hidingCursor ? surface.visibleCursorCell.map { surface.convert($0, to: view) } : nil
        let host: UIView = model.isTUI ? tuiClip : scrollView
        let rows = TerminalStillPlan.rowsClip(bounds: view.bounds, topInset: model.isTUI ? tuiClip.frame.minY : scrollView.contentInset.top,
                                              composerTop: bottomStack.frame.minY)
            .intersection(host.convert(host.bounds, to: view))
        var capture = TerminalPageCapture(bounds: view.bounds, scale: Self.snapshotScale, surface: nil, fallback: nil,
                                          surfaceClip: rows.isNull ? .zero : rows, surfaceFrame: .null, cursor: cursor,
                                          background: terminalBackground)
        guard !rows.isNull, !rows.isEmpty, surface.isDescendant(of: host) else { return capture }
        // Where a page puts its rows with the keyboard down: a frame drawn without a page is
        // composed the same way (`TerminalPreviewCapture`).
        if !model.keyboardVisible {
            TerminalPageGeometry.last = TerminalPageGeometry(bounds: view.bounds, rows: rows,
                                                             surfaceMinX: surface.convert(surface.bounds, to: view).minX,
                                                             surfaceWidth: surface.bounds.width)
        }
        let clip = view.convert(rows, to: surface)
        if let copy = surface.presentedCopy(clip: clip) {
            // The surface drawn from the frame Ghostty presented: the render
            // server's copy of a live Metal surface came out black on the rig (V5-6).
            capture.surface = copy
            capture.surfaceFrame = surface.convert(copy.frame, to: view)
        } else if let presented = surface.presentedImage(clip: clip) {
            // The copy failed (an unexpected surface format): the frame
            // rendered here, on the main thread, as before the copy.
            sizingLog.notice("still: presented copy failed, rendered on the main thread")
            capture.fallback = presented.image
            capture.surfaceFrame = surface.convert(presented.frame, to: view)
        } else {
            sizingLog.notice("still: no presented frame; background only")
        }
        return capture
    }

    static let snapshotScale: CGFloat = 2

    // MARK: Files and links (embedded)

    private weak var artifactsHost: UIViewController?

    func presentArtifacts() {
        guard artifactsHost == nil, presentedViewController == nil else { return }
        let model = model
        let host = UIHostingController(rootView: ArtifactsSheet(model: model).onDisappear { model.showArtifacts = false })
        host.overrideUserInterfaceStyle = .unspecified
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersGrabberVisible = true
        }
        artifactsHost = host
        present(host, animated: true)
    }

    /// A composer attachment's full-screen preview (UIKit, as Files and Artifacts is).
    func presentFilePreview(_ request: FilePreviewRequest) {
        guard presentedViewController == nil else { return }
        request.present(from: self)
    }

    func dismissArtifacts() {
        guard let host = artifactsHost, host.presentingViewController != nil, !host.isBeingDismissed else { return }
        host.dismiss(animated: true)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        #if DEBUG
        frameLog.stop()
        #endif
        stopBlankWatch()
        stopFollowFallback()
        // The card as the page leaves: the frame copied here, composed off the main thread
        // (`takeCard`); a blank frame never replaces a card that shows something.
        #if DEBUG
        let leaveStart = CACurrentMediaTime()
        #endif
        if chrome == .embedded, !model.cardIsFresh, let still = self.capture(hidingCursor: false) { model.takeCard(still) }
        #if DEBUG
        TerminalLeaveTiming.note(ms: (CACurrentMediaTime() - leaveStart) * 1000)
        #endif
    }

    /// The terminal or the composer gained or lost focus.
    func inputFocusChanged() {
        // The key row shows with or without focus (classic); nothing to fold.
    }

    /// The model's composer or Hide Toolbar state changed: fold or unfold the
    /// key row and the composer, reflowed over 0.25 s (classic's dock).
    func dockChanged() {
        dock.chromeHidden = model.chromeHidden
        dock.composerPresented = model.composerPresented
        guard keyRowCollapsed != nil else { return }
        keyRowCollapsed.isActive = !dock.showsKeyRow
        composerCollapsed.isActive = !dock.showsComposer
        keyRowGap.constant = dock.showsKeyRow && dock.showsComposer ? TerminalDockMetrics.keyRowGap : 0
        dockBottomMargin.constant = dock.showsKeyRow || dock.showsComposer ? -8 : 0
        let revealsKeyRow = keyBarClip.isHidden && dock.showsKeyRow
        keyBarClip.isHidden = !dock.showsKeyRow
        // Unfolding: the row fades in once its slot is open, never over the composer.
        if revealsKeyRow { keyBarClip.alpha = 0 }
        composerHost.view.isHidden = !dock.showsComposer
        updateBottomBacking()
        view.setNeedsLayout()
        // motion: allow UIKit dock reflow, one bounded 0.25 s pass like classic's band; Reduce Motion applies it at once.
        let animate = view.window != nil && !UIAccessibility.isReduceMotionEnabled
        if animate {
            dockReflow += 1
            let reflow = dockReflow
            UIView.animate(withDuration: 0.25, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState, .allowUserInteraction]) {
                self.view.layoutIfNeeded()
            } completion: { _ in
                // A newer reflow is still moving the slot: its completion fades the row in.
                if reflow == self.dockReflow {
                    // motion: allow the same gate as the reflow above (Reduce Motion skips it).
                    // Interruptible: the key row takes taps while it fades in.
                    UIView.animate(withDuration: 0.15, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                        self.keyBarClip.alpha = 1
                    }
                }
                self.keyboardDidChange()
            }
        } else {
            view.layoutIfNeeded()
            keyBarClip.alpha = 1
            keyboardDidChange()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if coverLayout.topInset != chromeTop { coverLayout.topInset = chromeTop }
        // The page's side insets as its grid card has them (leading and trailing).
        let mirrored = view.effectiveUserInterfaceLayoutDirection == .rightToLeft
        let sides = mirrored ? (embeddedInsets.right, embeddedInsets.left) : (embeddedInsets.left, embeddedInsets.right)
        if coverLayout.leading != sides.0 { coverLayout.leading = sides.0 }
        if coverLayout.trailing != sides.1 { coverLayout.trailing = sides.1 }
        keyboardDock.refresh()
        measured("layout-terminal") { layoutTerminal() }
        startSession()
    }

    /// The session starts once the page has a surface, and with the size the page settled on:
    /// its attach carries that size, and a session attached ahead of its page is adopted
    /// with it, so the Mac's PTY is sized once for an open. Not while a first size is still
    /// settling (`measuredGrid`): that one is the chrome's first pass, not the page's.
    private func startSession() {
        guard !started, surface.surface != nil, cell.height > 0, resizeSettle.pending == nil else { return }
        started = true
        model.pageSessionStarts()
        model.session.start { [weak self] event in
            guard let self else { return }
            self.measured("session-event") { self.sessionEvent(event) }
        }
    }

    #if DEBUG
    /// DEBUG (termqa round 8): what each Ghostty point tag reads for a few rows.
    var debugRowProbe: String {
        func short(_ text: String?) -> String {
            guard let text else { return "nil" }
            let line = text.split(separator: "\n", omittingEmptySubsequences: false).first.map(String.init) ?? ""
            return "\"" + String(line.prefix(24)) + "\""
        }
        let rows = surface.grid.rows
        let total = scrollbar.total
        var parts = ["sb=\(total)/\(scrollbar.offset)/\(scrollbar.visible) grid.rows=\(rows) pinned=\(viewportTop) doc=\(originRow)+\(documentRows)"]
        for y in [0, 1, rows - 1, rows, rows + 1, total - rows, total - 1] where y >= 0 {
            parts.append("screen[\(y)]=" + short(surface.debugReadRow(tag: GHOSTTY_POINT_SCREEN, y: y)))
        }
        for y in [0, 1, rows - 1] { parts.append("viewport[\(y)]=" + short(surface.debugReadRow(tag: GHOSTTY_POINT_VIEWPORT, y: y))) }
        for y in [0, 1, rows - 1] { parts.append("active[\(y)]=" + short(surface.debugReadRow(tag: GHOSTTY_POINT_ACTIVE, y: y))) }
        for y in [0, rows - 1] { parts.append("history[\(y)]=" + short(surface.debugReadRow(tag: GHOSTTY_POINT_SURFACE, y: y))) }
        if let rect = surface.debugScreenRectangle() {
            let lines = rect.split(separator: "\n", omittingEmptySubsequences: false)
            parts.append("rect.lines=\(lines.count) rect[0]=\(short(lines.first.map(String.init))) rect[last]=\(short(lines.last.map(String.init)))")
            if total > 0, total - 1 < lines.count { parts.append("rect[total-1]=" + short(String(lines[total - 1]))) }
        }
        if let full = surface.screenText() { parts.append("screenText.lines=\(full.split(separator: "\n", omittingEmptySubsequences: false).count)") }
        return parts.joined(separator: " | ")
    }

    /// DEBUG: the dock as the page lays it out (`terminal.dock.probe`): its frames, what hides
    /// it, the views above it that cover it, and what a finger at the key row's and the composer's
    /// centres would touch (`dock` when it is this page's dock, `offscreen` outside the window, or
    /// the view that takes the touch instead).
    var dockProbeLine: String {
        func r(_ rect: CGRect) -> String { "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width))x\(Int(rect.height))" }
        func touch(_ target: UIView) -> String {
            guard let window = view.window, !target.isHidden else { return "none" }
            let point = target.convert(CGPoint(x: target.bounds.midX, y: target.bounds.midY), to: window)
            guard window.bounds.contains(point) else { return "offscreen" }
            guard let hit = window.hitTest(point, with: nil) else { return "nothing" }
            return hit.isDescendant(of: bottomStack) ? "dock" : "\(type(of: hit))"
        }
        var hidden: [String] = []
        var node: UIView? = bottomStack
        while let current = node {
            if current.isHidden || current.alpha < 0.01 { hidden.append("\(type(of: current))(hidden \(current.isHidden) alpha \(current.alpha))") }
            node = current.superview
        }
        let above = view.subviews.drop { $0 !== bottomStack }.dropFirst()
            .filter { !$0.isHidden && $0.alpha > 0.01 && $0.frame.intersects(bottomStack.frame) && $0.bounds.width > 2 }
            .map { "\(type(of: $0))" }
        return "page=\(model.title) interactive=\(view.isUserInteractionEnabled) axHidden=\(view.accessibilityElementsHidden) "
            + "stack=\(r(bottomStack.frame)) stackInWindow=\(r(bottomStack.convert(bottomStack.bounds, to: nil))) "
            + "keyRow=\(r(keyBarClip.frame)) keyRowHidden=\(keyBarClip.isHidden) keyRowAlpha=\(keyBarClip.alpha) "
            + "composer=\(r(composerHost.view.frame)) composerHidden=\(composerHost.view.isHidden) "
            + "guide=\(r(keyboardDock.guide.layoutFrame)) view=\(r(view.bounds)) viewInWindow=\(r(view.convert(view.bounds, to: nil))) "
            + "window=\(view.window != nil) insets=\(Int(embeddedInsets.top)),\(Int(embeddedInsets.bottom)) "
            + "chromeHidden=\(model.chromeHidden) composerPresented=\(model.composerPresented) coldFrame=\(model.coldFrame != nil) "
            + "link=\(model.connectionState) tui=\(model.isTUI) keyboardShown=\(keyboardTracker.isShown) "
            + "touchKeyRow=\(touch(keyBarClip)) touchComposer=\(touch(composerHost.view)) "
            + "hidden=[\(hidden.joined(separator: " "))] above=[\(above.joined(separator: " "))]"
    }

    /// DEBUG diagnostics for the demo timeline.
    var debugState: String {
        let grid = surface.grid
        return "sb=\(scrollbar.total)/\(scrollbar.offset)/\(scrollbar.visible) doc=\(originRow)+\(documentRows) top=\(viewportTop) rows=\(surfaceRows) tui=\(tuiRows) grid=\(grid.columns)x\(grid.rows) cell=\(cell) off=\(Int(scrollView.contentOffset.y)) size=\(Int(scrollView.contentSize.height)) inset=\(Int(scrollView.contentInset.top)),\(Int(scrollView.contentInset.bottom)) follow=\(following) cursor=\(surface.cursorViewportRow.map(String.init) ?? "-") draws=\(surface.draws) presents=\(surface.presents) presented=\(presentedTop) pacing(frames/hitches/longestMs/stepMs)=\(FlingAnimator.pacing.frames)/\(FlingAnimator.pacing.hitches)/\(String(format: "%.1f", FlingAnimator.pacing.longestMs))/\(String(format: "%.2f", FlingAnimator.pacing.stepMs)) kbguide=\(Int(keyboardDock.guide.layoutFrame.minY)) stack=\(Int(bottomStack.frame.minY))-\(Int(bottomStack.frame.maxY)) keybar=\(Int(keyBarClip.frame.minY))-\(Int(keyBarClip.frame.maxY)) view=\(Int(view.bounds.height)) safe=\(Int(view.safeAreaInsets.top)),\(Int(view.safeAreaInsets.bottom)) tuiclip=\(Int(tuiClip.frame.minY))-\(Int(tuiClip.frame.maxY)) tuihost=\(Int(tuiClip.frame.minY + tuiHost.frame.minY))+\(Int(tuiHost.frame.height)) surface.y=\(Int(surface.frame.minY)) shift=\(tuiRowShift) lift=\(Int(tuiKeyboardLift)) held=\(tuiGridHold.heldRows.map(String.init) ?? "-")"
    }
    #endif

    // MARK: Session

    /// Output waiting for the next display frame (see `pumpOutput`).
    private var output = TerminalOutputQueue()
    /// Runs while output is waiting; stopped when the queue is drained.
    private var outputLink: CADisplayLink?
    /// One batch with Ghostty at a time, one started per display frame, and
    /// never mid-burst (`TerminalFeedPacer`, r13 D1). `-CmuxMobileNoBurstHold` for A/B.
    private var pacer = TerminalFeedPacer(holdsBursts: !CommandLine.arguments.contains("-CmuxMobileNoBurstHold"))
    private var feedInFlight: Bool { pacer.inFlight }
    /// The bytes of the batch Ghostty is parsing.
    private var feedInFlightBytes = 0
    /// Wakes the pump when output waits only for its burst to end.
    private var burstWake: DispatchWorkItem?
    private var burstWakeTime: CFTimeInterval = 0
    /// The session was asked to stop delivering output (the queue is over its high water).
    private var outputPaused = false
    /// The row shift's state; used only on the surface's output queue, in feed order.
    private let rowShift = RowShiftBox()
    /// What the output pump did: display frames it ran on, pump calls and
    /// batches handed to Ghostty. For tests and benches.
    private(set) var outputCounts = TerminalOutputPumpCounts()
    /// Session bytes queued and not yet handed to Ghostty.
    var outputPendingBytes: Int { output.pendingBytes }
    /// How often a page nobody can see hands its queued output to Ghostty.
    static let hiddenFeedInterval: TimeInterval = 1

    private func sessionEvent(_ event: TerminalSessionEvent) {
        #if DEBUG
        if case .connection(let state) = event, state.isAttached { debugDrew("attached") }
        #endif
        switch event {
        case .connection, .exited, .alternateScreen(false):
            // A disconnect, a reattach, the process gone or the app off the
            // alternate screen: a keyboard hold ends now (its held frame, if
            // a reset waits behind it, is taken before the replay is fed).
            let leaving = event == .alternateScreen(false)
            apply(replayHold.arrived(event, isTUI: model.isTUI, heldRows: tuiGridHold.heldRows, pageRows: tuiRows).release, pageWide: leaving)
            // Nothing waits for an answer any more: a reattach replays at the
            // grid it has, an app off the alternate screen keeps no hold.
            claimsInFlight.removeAll()
            output.clearStale()
        default:
            break
        }
        switch event {
        case .output(let data):
            latencyMeter.outputArrived(bytes: data.count)
            let isReset = data == Self.mirrorReset
            if isReset {
                sizingLog.notice("mirror reset cause=session-reset (the session's replay follows)")
                #if DEBUG
                TerminalScrollProbe.shared?.rowsReset()
                TerminalScrollProbe.shared?.rebuild("reset", rows: scrollbar.total,
                                                    how: scrollView.isTracking ? "finger" : gestureOwnsPage ? "fling" : probePhase.rawValue)
                debugDrew("reset")
                #endif
                holdAwaitsReset = false
                // The rows being read are rebuilt from the replay: a reader
                // goes back to their rows once it is in (V2-3,
                // TerminalReadingMark); otherwise to the prompt. A place
                // waiting for older rows is placed by this reset's replay.
                olderRowsAsked = false
                #if DEBUG
                let resetTopRow = TerminalScrollProbe.shared == nil ? "" : probeTopRow
                #else
                let resetTopRow = ""
                #endif
                // Where every row is now, for the replay's rows to go to (`placeRebuiltRows`).
                // A reset inside another one's replay: the document is still the first one's.
                if rebuild != nil, replayGate.isReplaying || rebuildAwaitsReport, !model.isTUI {
                    if olderFetchOut { rebuild?.olderRows = true }
                } else {
                    let readerRow = readingAnchor()?.row
                    rebuild = model.isTUI ? nil : document.map {
                        Rebuild(document: $0, total: scrollbar.total, readerRow: readerRow, olderRows: olderFetchOut)
                    }
                    rebuildTouched = false
                }
                rebuildBroughtOlderRows = rebuild?.olderRows ?? olderFetchOut
                replayRows = nil
                replayRowsEpoch &+= 1
                placeAwaitsRows = false
                reportOverdue = false
                // A new mirror: the next row count is its first (not a change from the last mirror's),
                // and whether it is full is learned again (a reattach's replay can hold far fewer rows).
                reportAcrossReset = true
                mirrorFull = nil
                prunePage = nil
                readerHoldSpent = false
                if readerHolding {
                    readerHolding = false
                    probeCount("reader-hold-ended")
                }
                if readerDraining { probeCount("reader-drain-rebuilt") }
                readerDraining = false
                readerDrainEnds = nil
                pruneWitnesses = []
                totalsLately = []
                rebuildAwaitsReport = false
                olderFetchOut = false
                let held = !model.isTUI && document != nil && gestureOwnsPage && scroll.isInteracting
                if held, rebuild != nil { rebuildTouched = true }
                measured("reset-mark") { markReadingPosition() }
                // Held for the keyboard: the frame is held when it is fed.
                let stillBefore = freezeView != nil
                if replayHold.arrived(event, isTUI: model.isTUI, heldRows: tuiGridHold.heldRows, pageRows: tuiRows).takeHeldFrame {
                    freezeLastFrame()
                }
                if stillBefore, heldRows?.placedAt != nil {
                    // Placed by the reset before this one: where the reader is now goes by its numbers.
                    let row = readingAnchor()?.row
                    heldRows = row == nil ? nil : heldRows
                    heldRows?.readerRow = row ?? 0
                    heldRows?.placedAt = nil
                }
                probeNote(String(format: "reset: %@%@ state=%@ off=%.0f of %.0f, %d rows; mark %@; still %@",
                                 scrollView.isTracking ? "finger down" : "no finger", scrollView.isDecelerating ? ", decelerating" : "",
                                 String(describing: scroll.state), scrollView.contentOffset.y, maxOffsetY, scrollbar.total,
                                 readingMark != nil ? "kept" : pendingRestore != nil ? "pending" : "none",
                                 freezeView == nil ? "NONE" : stillBefore ? "kept from before" : "taken") + "; " + resetTopRow)
                // Held already (a second reset, D4): the frame that releases
                // it is one placed after this reset's replay.
                placedSinceHold = false
                freezeBatches = 0
                // A second reset (D4) waits for its own replay.
                readingMarkAwaitsReport = false
                // A finger or a fling keeps the page: the replay's rows are put under it.
                if !held { scroll.reset() }
                armReplayDeadline()
            }
            if isReset {
                replayStartedAt = CACurrentMediaTime()
                replayBytes = 0
            } else if replayGate.isReplaying {
                replayBytes += data.count
            }
            // (What waits before a reset is parsed before its replay: output held for a reader can be megabytes.)
            replayGate.received(data.count, isReset: isReset, at: CACurrentMediaTime(), unparsed: output.pendingBytes + feedInFlightBytes)
            // A key's lone echo is fed at once; anything else waits for its burst to end.
            pacer.arrived(at: CACurrentMediaTime(), bytes: data, keyAt: model.session.lastKeyAt)
            #if DEBUG
            if TerminalFrameLog.isEnabled { frameLog.outputArrived() }
            #endif
            // Per chunk: queue the bytes and nothing else. Parsing, the row
            // shift and the artifact scan happen once per display frame.
            model.ingest(event)
            output.append(data)
            latencyMeter.queueDepth(bytes: output.pendingBytes)
            if !outputPaused, output.isOverHighWater {
                outputPaused = true
                model.session.setOutputPaused(true)
            }
            scheduleOutput()
        case .alternateScreen(let on):
            // In order with the bytes: applied once the bytes before it were parsed.
            output.append(alternateScreen: on)
            scheduleOutput()
        case .hostGrid(let columns, let rows):
            // The Mac's shorter grid while the keyboard still rises: it and
            // what follows wait for the keyboard to stop (`replayHold`).
            _ = replayHold.arrived(event, isTUI: model.isTUI, heldRows: tuiGridHold.heldRows, pageRows: tuiRows)
            // In order with the bytes too: the mirror takes the Mac's new
            // grid right before the first byte drawn for it. An answer to a
            // resize older than the newest waits in the queue; the newest
            // answer drops it (its reset clears whatever it would draw).
            let stale = answerIsStale(.init(columns: columns, rows: rows))
            output.append(hostGrid: columns, rows: rows, stale: stale)
            if stale {
                sizingLog.notice("answer \(columns, privacy: .public)x\(rows, privacy: .public) is for an older resize: it waits for the newest")
                armStaleAnswerExpiry()
            } else if case let droppedBytes = output.dropStaleAnswers(), droppedBytes > 0 {
                latencyMeter.dropped(bytes: droppedBytes)
                replayGate.dropped(droppedBytes)
                sizingLog.notice("older answers dropped: the newest one is \(columns, privacy: .public)x\(rows, privacy: .public)")
                // A dropped grid may have been the one the keyboard hold
                // waits for: the hold is judged again for the newest.
                replayHold.gridTaken()
                _ = replayHold.arrived(event, isTUI: model.isTUI, heldRows: tuiGridHold.heldRows, pageRows: tuiRows)
            }
            scheduleOutput()
        case .hostGridOwner(let name):
            // In order with the grid events: the owner and the grid it set
            // change together, never the name first next to the old grid.
            if output.isEmpty {
                hostGridOwner = name
            } else {
                output.append(hostGridOwner: name)
                scheduleOutput()
            }
        case .inputNotSent:
            // Keys refused, or held through an outage and dropped: their
            // predicted glyphs would stand for keys that never arrive.
            inputRefused = true
            surface.prediction?.inputDropped()
            model.ingest(event)
        case .connection(let state):
            // The link went down with keys on it: the ones in flight may be
            // held, resent or dropped, and their echoes may never come.
            if !state.isAttached { surface.prediction?.inputDropped() }
            // An older-rows fetch's reset comes before its attach is reported: one that brought
            // none (a resumed attach) is over, and the next scroll up may ask again.
            if state.isAttached { olderFetchOut = false }
            model.ingest(event)
        default:
            model.ingest(event)
        }
    }

    /// The session refused the input `send` was just given (`.inputNotSent`
    /// during the call): prediction does not record it.
    private var inputRefused = false

    /// Feeds at once when nothing was fed in this display frame (an echo is
    /// not held back to the next frame); otherwise the display link feeds at
    /// the start of the next frame. Either way, at most one batch per frame.
    /// A page nobody can see feeds on `hiddenFeedInterval` instead (`feedsHidden`).
    private func scheduleOutput() {
        // Held for the keyboard: no display link meanwhile (`keyboardStopped`
        // schedules again).
        if replayHold.holding { return }
        // Not sized yet: its first size schedules again (`pumpOutput`).
        if !surface.hasSize { return }
        if feedsHidden { return armHiddenFeed() }
        // Held for a reader on the mirror's oldest rows: no display link meanwhile (`readerHoldMayEnd`).
        if !feedInFlight, holdsForReader() { return readerHoldBegan() }
        if pacer.canFeed(at: CACurrentMediaTime()) {
            pumpOutput()
        } else {
            armBurstWake()
        }
        guard outputLink == nil, !output.isEmpty || feedInFlight else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(owner: self) { [weak self] in
            // A new frame: one more batch may go.
            self?.outputCounts.frameTicks += 1
            self?.pacer.newFrame()
            self?.pumpOutput()
        }, selector: #selector(DisplayLinkProxy.step(_:)))
        link.preferredFrameRateRange = .terminal
        link.add(to: .main, forMode: .common)
        outputLink = link
    }

    private var frameInterval: CFTimeInterval {
        let fps = view.window?.screen.maximumFramesPerSecond ?? 60
        return 1 / Double(max(30, fps))
    }

    /// One display frame: hands Ghostty the next batch (at most
    /// `TerminalOutputQueue.frameBudget` bytes) when the previous one is
    /// parsed, applying alternate screen switches in order on the way.
    /// Output waits only for its burst to end (no display frame may come
    /// first: the link stops when nothing is in flight): look again then.
    private func armBurstWake() {
        guard let wake = pacer.wakeTime(at: CACurrentMediaTime()) else { return }
        if burstWake != nil, burstWakeTime <= wake { return }
        burstWake?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.burstWake = nil
                self.pumpOutput()
            }
        }
        burstWake = item
        burstWakeTime = wake
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, wake - CACurrentMediaTime()), execute: item)
    }

    /// The queue's next step is the Mac's shorter grid that came while the
    /// keyboard rose, and the keyboard still moves: hold there
    /// (`replayHold`), until `keyboardStopped` or the movement's end.
    private func holdsAtGrid() -> Bool {
        if replayHold.holding { return true }
        // An older resize's answer waits for the newest one (or its expiry).
        if output.nextHostGridIsStale {
            stopOutputLink()
            return true
        }
        guard replayHold.holdsAt(nextIsGrid: output.nextHostGrid != nil) else { return false }
        stopOutputLink()
        let deadline = max(0, keyboardMoveEnds - CACurrentMediaTime()) + 0.1
        let movement = keyboardMovement
        DispatchQueue.main.asyncAfter(deadline: .now() + deadline) { [weak self] in
            // A did-show or did-hide that never came (filtered, or a page
            // that left): the hold ends with the movement (not a newer one).
            guard let self, self.replayHold.holding, self.keyboardMovement == movement else { return }
            self.keyboardStopped()
        }
        return true
    }

    /// Hands Ghostty the next batch. `catchUp` (a hidden page's turn, or the
    /// page shown again) takes up to `hiddenFeedBudget` bytes in one batch,
    /// with no wait for a display frame or a burst's end: nothing is drawn
    /// until the page is seen, and once it is, what it shows is current.
    private func pumpOutput(catchUp: Bool = false) {
        measured("pump") { pump(catchUp: catchUp) }
    }

    private func pump(catchUp: Bool) {
        outputCounts.pumps += 1
        // Not before Ghostty has the surface's size: its terminal is at the placeholder grid
        // (36 x 12 on a phone) until then, and a mirror's resize keeps the rows parsed there
        // (Claude Code's screen stayed wrapped in that block, Aziz 2026-12-05). The output
        // waits here, under backpressure, and the row shift is worked out at the real grid;
        // the first size schedules it (`TerminalSurfaceView.onFirstSize`).
        guard surface.hasSize else {
            stopOutputLink()
            return
        }
        // The Mac's redraw waits for the keyboard to stop (`replayHold`).
        if replayHold.holding { return }
        // What waits would take the rows a reader is on (`holdsForReader`).
        if !feedInFlight, holdsForReader() {
            readerHoldBegan()
            stopOutputLink()
            return
        }
        if !feedInFlight { readerHoldEnded() }
        // A finger came down behind output fed in full: the frame of that first (`owesFollowMove`).
        if !catchUp, !feedInFlight, glide == nil, gestureOwnsPage, staysBehindOutput,
           CACurrentMediaTime() - followedFeedAt < Self.followedFeedTime { return }
        if !catchUp, !pacer.canFeed(at: CACurrentMediaTime()) {
            armBurstWake()
            return
        }
        // A reader above the end of a full mirror: each batch appends less than the mirror
        // drops at once, so the hold above is judged again before the reader's rows can go.
        let guarded = guardsReader()
        // What waited for a reader who went back to the prompt is spread over the frames of
        // `readerDrainTime`: a batch of hundreds of rows drops a page of the mirror and appends most of
        // one, and the page then stood up to 11 rows short of the end for a frame.
        let drain = guarded || catchUp ? nil : readerDrainShare()
        // The newest rows move away under a page that does not go with them: fewer at a time than a
        // frame holds above the page, so the frame that comes still covers it. (In a full copy and behind
        // held output too, whose own pieces are larger.)
        let nearEnd = !catchUp && staysBehindOutput
        let rowLimit = nearEnd ? TerminalOutputQueue.RowLimit(columns: surface.grid.columns, most: max(8, frameSpareRows / 3),
                                                              mostInOneChunk: frameSpareRows) : nil
        let least = nearEnd ? 0 : drain ?? 0
        let lineFeeds: Int? = guarded ? max(32, prunePageLeast / 2) : drain == nil ? nil : Self.readerDrainRows
        let budget = guarded
            ? min(TerminalOutputQueue.interactingBudget, max(1024, prunePageLeast * max(1, surface.grid.columns) / 2))
            : drain != nil
            ? Self.readerDrainBudget
            : catchUp
            ? Self.hiddenFeedBudget
            // A pull on the composer is a finger on the page too: each of its frames moves the page's insets and
            // asks Ghostty for the viewport under the terminal lock a batch's parse holds (a full batch held the
            // main thread for 300 to 1000 ms per pull, ComposerPullDownFramesUITests).
            : TerminalOutputQueue.budget(interacting: (scroll.isInteracting || nearEnd || composerPull?.isPulling == true)
                                         && !Self.legacyInteraction && !replayGate.isReplaying)
        while !feedInFlight, !holdsAtGrid(),
              let step = output.next(budget: max(budget, least), lineFeeds: lineFeeds, least: least,
                                     wholeChunks: guarded || readerDraining || nearEnd, rows: rowLimit) {
            switch step {
            case .alternateScreen(let on):
                model.ingest(.alternateScreen(on))
                applyMode(tui: on)
            case .hostGrid(let columns, let rows):
                replayHold.gridTaken()
                #if DEBUG
                if appliedHostColumns != columns || appliedHostRows != rows { debugDrew("\(columns)x\(rows)") }
                #endif
                appliedHostColumns = columns
                appliedHostRows = rows
                // The Mac's grid changed: a resize the phone sent before is answered.
                if TerminalResizeSettle.Size(columns: columns, rows: rows) != sentGridBefore { sentGridBefore = nil }
                syncHostGrid()
                #if DEBUG
                probeGrids()
                #endif
            case .hostGridOwner(let name):
                hostGridOwner = name
            case .bytes(let data):
                syncHostGrid()
                viewportStaysWithReader()
                fedAt = CACurrentMediaTime()
                if scroll.isFollowing, !gestureOwnsPage { followedFeedAt = fedAt }
                outputCounts.batches += 1
                pacer.started(frameEnd: outputLink?.targetTimestamp ?? CACurrentMediaTime() + frameInterval,
                              queueEmpty: output.isEmpty)
                model.scanOutput(data)
                firstEcho.fed(data)
                #if DEBUG
                devProbe?.fed(data)
                #endif
                let transform: (@Sendable (Data) -> Data)?
                if let remote = feedHostRows {
                    let offset = max(0, surface.grid.rows - remote)
                    let box = rowShift
                    transform = { box.filter($0, offset: offset, remoteRows: remote) }
                } else {
                    transform = nil
                }
                let raw = data.count
                feedInFlightBytes = raw
                let parseBegan = latencyMeter.batchBegan()
                #if DEBUG
                let traced = TerminalLatencyTrace.shared.isTraced(model.session)
                if traced { TerminalLatencyTrace.hit(.fed, data: data) }
                #endif
                surface.feed(data, transform: transform) { [weak self] in
                    guard let self else { return }
                    #if DEBUG
                    if traced { TerminalLatencyTrace.hit(.gparsed, bytes: raw) }
                    #endif
                    self.latencyMeter.batchParsed(since: parseBegan)
                    self.measured("output-batch") { self.outputProcessed(raw) }
                }
            }
        }
        if outputPaused, output.isUnderLowWater {
            outputPaused = false
            model.session.setOutputPaused(false)
        }
        if output.isEmpty, !feedInFlight {
            pacer.drained()
            stopOutputLink()
            readerDrained()
        }
    }

    private func stopOutputLink() {
        outputLink?.invalidate()
        outputLink = nil
    }

    // MARK: Output held for a reader on a full mirror's oldest rows

    /// A full mirror drops its oldest page of rows (about 880 at 53 columns) for each page of new
    /// ones. A reader at rest on those rows saw every row on screen replaced, once per page of
    /// output, with no touch (Aziz, 2026-12-17: "isn't there a viewport jump in the terminal?").
    /// Rows the mirror dropped cannot be shown again, so the output that would drop them waits
    /// here instead, for as long as the reader stays on them and at most `readerHoldLimit` bytes:
    /// the session is never paused for it (a channel left unread for seconds is closed by the
    /// link, and the reattach resets the mirror and lets go of the phone's size on the Mac).
    /// Past the limit the output goes, the rows with it, and the hold starts again once the
    /// queue is empty. Following, a reset or a full-screen app's start end it. A Jump to bottom from held
    /// rows glides over the rows as they are (what waited would drop a page of them every other
    /// frame of the glide) and the output goes on when it ends at the prompt. A tap on the status bar asks
    /// for the first rows as its glide starts, so the output waits from there.
    /// (Under the queue's high water, 8 MiB, where the session is asked to pause. The bench's agent
    /// redraws 57 KB a second: 105 s of it. An agent at 10 KB a second: ten minutes.)
    static let readerHoldLimit = 6 << 20
    /// The fewest and the most rows the mirror dropped at once, since its last reset.
    private var prunePage: (least: Int, most: Int)?
    /// (A count taken with a viewport request out can be a few rows: never less than 128, under a
    /// page of any grid a phone or an iPad shows; about 230 rows at 200 columns.)
    private var prunePageLeast: Int { max(128, prunePage?.least ?? 1024) }
    /// Notes of a hold's start and end left for the probe's timeline (a reader who scrolls down
    /// through held output starts and ends one per page of rows).
    private var readerHoldNotes = 12
    /// The held output went over `readerHoldLimit`, or a clear of the scrollback is behind it: it is
    /// fed until the queue is empty.
    private var readerHoldSpent = false
    /// Output waits for the reader (the display link is stopped; `readerHoldMayEnd` starts it).
    private var readerHolding = false
    /// What waited for the reader is being fed, until the queue is empty (not what went over
    /// the limit: that goes at once).
    private var readerDraining = false
    /// When all of it is to be fed: `readerDrainTime` after its first frame, or as soon as it can
    /// be for someone who types or clears (their key's echo and the clear wait behind it).
    private var readerDrainEnds: CFTimeInterval?
    static let readerDrainTime: CFTimeInterval = 2.5
    /// A frame feeds this many rows of it (at most this many bytes), or its share of the time
    /// left when that is more.
    static let readerDrainBudget = 24 << 10
    static let readerDrainRows = 48
    /// Rows from the mirror's oldest in which a reader holds the output: three of the pages it
    /// drops (one may be dropped by the batch in flight, one by a row count still to come).
    private var readerHoldRows: Int {
        min(3 * (prunePage?.most ?? 1024), max(surfaceRows, scrollbar.total / 3))
    }

    /// A reader is above the end of a mirror that drops rows as it takes new ones, and the
    /// output waiting is still within what is held for them.
    private func guardsReader() -> Bool {
        // Not while the session is paused for the queue's high water (held then, the queue would
        // stay there and the link close the unread channel), nor with a switch to or from a
        // full-screen app or a clear of the scrollback waiting behind the bytes.
        guard mirrorIsFull, !readerHoldSpent, !model.isTUI, !scroll.isFollowing, !outputPaused,
              !replayGate.isReplaying, rebuild == nil, document != nil, !output.switchesScreen,
              !output.clearsScrollback else { return false }
        if output.pendingBytes > Self.readerHoldLimit {
            readerHoldSpent = true
            probeCount("reader-hold-spent")
            probeNote("output held for the reader is over \(Self.readerHoldLimit) bytes: it goes, and the oldest rows with it; \(probeTopRow)")
            return false
        }
        return true
    }

    /// The least a frame feeds of what waited for a reader, so that all of it (what comes meanwhile
    /// too) is on screen by `readerDrainEnds`; nil when nothing waited or its time is over.
    private func readerDrainShare() -> Int? {
        guard readerDraining else { return nil }
        let now = CACurrentMediaTime()
        // (A clear, or a full-screen app's start, waits behind the rest of it: that goes at once.)
        let ends = output.clearsScrollback || output.switchesScreen ? min(now, readerDrainEnds ?? now)
            : readerDrainEnds ?? now + Self.readerDrainTime
        readerDrainEnds = ends
        guard ends > now else { return nil }
        // (60 frames a second at most: a batch parsed late misses the next frame of a 120 Hz screen.)
        let frames = max(1, (ends - now) * 60)
        return min(TerminalOutputQueue.frameBudget, Int(Double(output.pendingBytes) / frames))
    }

    /// The queue is empty: nothing waits for a reader any more.
    private func readerDrained() {
        if readerDraining, let ends = readerDrainEnds {
            let late = CACurrentMediaTime() - ends
            probeCount("reader-drained")
            if late > 1.5 {
                probeCount("reader-drain-late")
                probeNote(String(format: "output held for the reader was on screen %.1f s after it was due", late))
            }
        }
        readerHoldSpent = false
        readerDraining = false
        readerDrainEnds = nil
    }

    /// The reader's rows are among the next the mirror drops: what waits is not fed.
    private func holdsForReader() -> Bool {
        guard guardsReader() else { return false }
        // (No viewport asked for yet, after the page's rows changed: the frame on screen says where the reader is.)
        let top = viewportTop >= 0 ? min(viewportTop, max(0, presentedTop)) : max(0, presentedTop)
        return top < readerHoldRows || (readerHolding && glide != nil)
    }

    /// What waited for the reader is being fed.
    private func readerHoldEnded() {
        guard readerHolding else { return }
        readerHolding = false
        readerDraining = !readerHoldSpent && output.pendingBytes > Self.readerDrainBudget
        probeCount("reader-hold-ended")
        if output.clearsScrollback {
            // The clear takes the rows the reader was on: nothing waits for them again before the queue
            // is empty. (Its last bytes were taken and not parsed yet, more output came, and that was
            // held for a reader on rows about to go.)
            readerHoldSpent = true
            probeCount("reader-hold-cleared")
        }
        guard readerHoldNotes > 0 else { return }
        readerHoldNotes -= 1
        probeNote("output held for the reader goes on (\(output.pendingBytes) bytes waited); \(probeTopRow)")
    }

    private func readerHoldBegan() {
        guard !readerHolding else { return }
        readerHolding = true
        readerDrainEnds = nil
        probeCount("reader-hold")
        if readerDraining { probeCount("reader-drain-held-again") }
        guard readerHoldNotes > 0 else { return }
        readerHoldNotes -= 1
        probeNote("output is held for a reader on the mirror's oldest rows (within \(readerHoldRows) of the first, \(scrollbar.total) rows); \(probeTopRow)")
    }

    /// The page moved, follows again or the mirror changed: output held for the reader goes on.
    private func readerHoldMayEnd() {
        guard readerHolding, !holdsForReader() else { return }
        readerHoldEnded()
        scheduleOutput()
    }

    // MARK: Output of a page nobody can see

    /// The page cannot be seen (out of its window: a warm tab behind
    /// another; or the app in the background): its output reaches Ghostty
    /// with no display link, in one batch per `hiddenFeedInterval` (Chrome's
    /// background-tab timer throttling: work nobody can see runs at most once
    /// a second). The mirror stays exact (every byte is parsed, in order, and
    /// backpressure still pauses the Mac), and shown again the page catches up
    /// at once (`pageShownChanged`). A reset's replay is fed as when shown:
    /// the replay gate's deadline counts from the reset.
    private var feedsHidden: Bool {
        surface.surface != nil && !surface.isShown && !replayGate.isReplaying
    }
    /// The hidden page's next turn; nil when none is due (one at a time,
    /// armed only while output waits).
    private var hiddenFeed: DispatchWorkItem?
    /// The most a hidden page hands Ghostty in one batch. A backlog of a
    /// full batch or more (a flood) goes on as soon as Ghostty parsed the
    /// last one, so the queue drains and backpressure lifts; Ghostty holds
    /// its terminal lock for a batch, so it stays short enough for the page
    /// shown in the middle of one.
    static let hiddenFeedBudget = 1 << 20

    /// Output waits on a hidden page: its next turn comes at most
    /// `hiddenFeedInterval` from now. Stops the display link and a burst
    /// wake; arms nothing when the queue is empty or a batch is in flight
    /// (the batch's end looks again, `continueAfterBatch`).
    private func armHiddenFeed() {
        stopOutputLink()
        burstWake?.cancel()
        burstWake = nil
        guard hiddenFeed == nil, !output.isEmpty, !feedInFlight else { return }
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.hiddenFeed = nil
                self.pumpOutput(catchUp: true)
            }
        }
        hiddenFeed = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.hiddenFeedInterval, execute: item)
    }

    /// A batch was parsed: on a hidden page, a full batch's backlog goes on
    /// now and a smaller rest waits for the next turn; on a shown one, the
    /// display link goes on while output waits.
    private func continueAfterBatch() {
        if feedsHidden {
            // (A reader above the end of a full mirror takes small batches: they go on one after another.)
            if output.pendingBytes >= Self.hiddenFeedBudget || (!output.isEmpty && guardsReader() && !holdsForReader()) {
                pumpOutput(catchUp: true)
            } else {
                armHiddenFeed()
            }
        } else if output.isEmpty {
            stopOutputLink()
        } else if outputLink == nil {
            // Shown while a hidden batch was in flight: the rest goes per frame.
            scheduleOutput()
        }
    }

    /// The surface's page came into view or left it (`TerminalSurfaceView.onShownChange`).
    private func pageShownChanged(_ shown: Bool) {
        guard shown else {
            // Hidden: the display link stops and output waits for the hidden turn.
            if feedsHidden { armHiddenFeed() }
            return
        }
        hiddenFeed?.cancel()
        hiddenFeed = nil
        guard !output.isEmpty || feedInFlight else { return }
        // Shown: what waited goes to Ghostty now, before the first frame,
        // and the rest (a flood's backlog) per display frame after it.
        pacer.newFrame()
        if !feedInFlight { pumpOutput(catchUp: true) }
        scheduleOutput()
    }

    /// Ghostty pruned `rows` of its oldest rows (`TerminalHistoryPrune`):
    /// everything held in absolute rows moves up by them, and the offset with
    /// the document, in this transaction, so the rows on screen stay put
    /// (also mid-fling: UIKit's deceleration and the fling continue from the
    /// moved offset).
    private func historyPruned(_ rows: Int) {
        sizingLog.notice("history pruned \(rows, privacy: .public) rows at the top (total \(self.scrollbar.total, privacy: .public)): rows held move up")
        #if DEBUG
        TerminalScrollProbe.shared?.rowsShifted(by: -rows, exact: scrollbar.offset < scrollbar.total - max(1, surfaceRows))
        probeCount("history-prune")
        #endif
        // Not a reflow's shrink (the grid's columns changed since the last report).
        // Nor a clear and reprint (`ESC[3J`: most of the rows go; a prune for newer rows takes a page of them).
        if reportColumns == surface.grid.columns, rows < scrollbar.total {
            mirrorFilled("its oldest \(rows) rows were pruned for newer ones")
            if rows > 0 { prunePage = (min(prunePage?.least ?? rows, rows), max(prunePage?.most ?? rows, rows)) }
        }
        scroll.shiftRows(by: -rows)
        presentedTop -= rows
        heldRows?.shift(by: -rows)
        surface.frameOrder.shiftRows(by: -rows)
        #if DEBUG
        probeHeldRows?.rows.top -= rows
        #endif
        viewportTop = max(0, viewportTop - rows)
        viewportTracker.shiftRows(by: -rows)
        endHold.pruned(rows)
        recentTops = recentTops.map { max(0, $0 - rows) }
        newestTop = newestTop.map { max(0, $0 - rows) }
        pruneWitnesses = pruneWitnesses.filter { $0.row >= rows }.map { (row: $0.row - rows, pair: $0.pair) }
        totalsLately = totalsLately.map { (time: $0.time, total: $0.total - rows) }
        steadyViewport = nil
        restoredMark = nil
        guard let current = document, cell.height > 0 else { return }
        let next = TerminalDocumentLayout(originRow: current.originRow - rows, endRow: current.endRow - rows)
        let reference = max(current.originRow, presentedTop + rows)
        let shiftY = next.contentY(ofRow: reference - rows, cellHeight: cell.height) - current.contentY(ofRow: reference, cellHeight: cell.height)
        document = next
        documentTotal = max(0, documentTotal - rows)
        settingOffset = true
        // The offset first: following, the page is at the end, and a shorter
        // content size set first clamps the offset to the new end, after
        // which the shift moved it up a second time.
        if shiftY != 0 {
            scrollView.contentOffset.y += shiftY
            glide?.rowsMoved(by: shiftY)
        }
        setContentHeight(next.contentHeight(cellHeight: cell.height))
        settingOffset = false
        place(atRow: presentedTop)
        // Copy Mode first: the selection it drew moves with it, so the selection's shift
        // below reads as its own drawing, not a finger's change.
        copyMode.shiftRows(by: -rows)
        selection.shiftRows(by: -rows)
        finder.shiftRows(by: -rows)
        copyModeRows = nil
    }

    /// Ghostty's rows in the scrollbar's numbering (`TerminalRowSpace`): the
    /// last reported total and viewport top. Each read goes to Ghostty in a
    /// numbering that addresses the row, or reads nil.
    private var rowReader: TerminalRowReader {
        surface.rowReader(totalRows: scrollbar.total, viewportTop: scrollbar.offset)
    }

    /// The reader's rows kept over a mirror reset (V2-3).
    private var readingMark: TerminalReadingMark?
    /// The replay is parsed; the mark is placed at the next scrollbar report.
    private var readingMarkAwaitsReport = false
    /// A reader's place still to be put back across resets: one handed over
    /// from the tab's previous host (``restoreScrollPlace(_:)``), or one above
    /// the rows a replay held, waiting for the older rows it asked for
    /// (`TerminalScrollRestore`). The next replay places it.
    private var pendingRestore: TerminalScrollRestore?
    /// Older rows were asked for and their reset has not come yet: the replay
    /// deadline and the held frame's cap leave the pending place alone until
    /// it does (a restore then would find the rows still missing).
    private var olderRowsAsked = false
    /// Flings a reset stopped to place the reader (demo and bench readout,
    /// `historyfling`).
    private(set) var flingsStoppedByReset = 0
    /// A fling reached within a screen of the oldest row held: the older
    /// rows are asked for when it ends. Their replay starts with a reset,
    /// and a reset stops a fling to place the reader, so asking mid-fling
    /// cut the first fling up short (Leo, 2026-11-21: "this claude code cli
    /// is often slow to scroll up and down from ios").
    private var olderRowsWanted = false
    /// A place is waiting to be put back (the held frame stays for it).
    private var restorePending: Bool { readingMark != nil || pendingRestore != nil || rebuildAwaitsReport }

    /// The mirror as it was when a reset came: the document its rows were laid out in, and
    /// their count. The replay's rows go under the page where these were (`placeRebuiltRows`).
    private struct Rebuild {
        var document: TerminalDocumentLayout
        var total: Int
        /// The reader's row at the reset, in that mirror's numbering (nil: following).
        var readerRow: Int?
        /// The replay is an older-rows fetch's: it starts further up, so a row is found by
        /// its distance from the end.
        var olderRows: Bool
    }
    private var rebuild: Rebuild?
    /// The replay is parsed and someone holds the page: its rows are placed at the next report.
    private var rebuildAwaitsReport = false
    /// A finger took the page while the replay was out: where it left the page stands.
    private var rebuildTouched = false
    /// The page is someone's while a replay comes in: its rows are put under it (`placeRebuiltRows`),
    /// not laid out from the end.
    private var rebuildKeepsPage: Bool {
        rebuild != nil && (stillScrolls || gestureOwnsPage || !scroll.isFollowing || rebuildTouched)
    }
    /// The document's first row is read again at the next measure: a replay rebuilt every row,
    /// so the rows above the first one written are the new mirror's, not the last one's.
    private var originScanDue = false
    /// The rows are being placed: nothing else moves the page meanwhile.
    private var placingRebuild = false
    /// Older rows were asked for and their reset has not come.
    private var olderFetchOut = false
    /// When they were asked for (0: none out).
    private var olderAskedAt: CFTimeInterval = 0
    /// When older rows are asked for and how many, and how long the last fetch took.
    private var olderRowsPlan = TerminalOlderRowsPlan()
    /// UIKit's spring is being ended by the screen (`carryFlingIntoOlderRows`): no gesture ends with it.
    private var endingSpring = false
    /// The page's speed under the gesture that has it (`didScroll`).
    private var pageSpeed = TerminalScrollSpeed()
    /// A deceleration ran into the oldest row held while the Mac has older ones: when, and
    /// at what speed (pt/s, negative). The page springs back there as at the start of the history.
    private var topEdgeHit: (at: CFTimeInterval, speed: CGFloat)?
    /// The Mac has rows older than the oldest one held, and the mirror can take them: asked
    /// for, being replayed, or left out. At a full mirror the oldest row held is the top of
    /// the page, as the start of the history is.
    private var olderRowsExist: Bool {
        olderFetchOut || rebuild?.olderRows == true || (model.session.historyRowsOmitted > 0 && !mirrorIsFull)
    }

    /// The mirror's scrollback is at its limit (Ghostty's `scrollback-limit-bytes`): it drops
    /// its oldest rows to take newer ones. Known from a prune as output came, or from an
    /// older-rows fetch whose replay it could not keep (`judgeOlderFetch`). Older rows asked
    /// for then are a replay of every row from the terminal's end, of which the mirror keeps
    /// the newest again: the rows it had, none older, and the reader's rows gone when they
    /// were near the top. So none are asked for while it is full.
    /// Kept with the columns it was full at (how many rows fit goes with them), its rows
    /// then (a clear leaves far fewer: `scrollbarReported`), and, known from a fetch alone,
    /// the history rows that fetch asked for: a mirror that comes to hold them was not full.
    private var mirrorFull: (columns: Int, rows: Int, asked: Int?)?
    private var mirrorIsFull: Bool {
        guard let full = mirrorFull else { return false }
        return full.columns == surface.grid.columns
    }
    /// The grid's columns at the last scrollbar report.
    private var reportColumns = 0
    /// An older-rows fetch still to be judged: the history rows the mirror held when it was
    /// asked for, and whether its replay is parsed.
    private var olderFetch: (rowsBefore: Int, parsed: Bool, short: Bool)?

    /// History rows the mirror holds above the Mac's screen, blank ones too.
    private var mirrorHistoryRows: Int {
        max(0, scrollbar.total - (feedHostRows ?? surface.grid.rows))
    }

    private func mirrorFilled(_ how: @autoclosure () -> String, asked: Int? = nil) {
        let known = mirrorIsFull
        mirrorFull = (surface.grid.columns, scrollbar.total, asked)
        guard !known else { return }
        let reason = how(), total = scrollbar.total, omitted = model.session.historyRowsOmitted
        sizingLog.notice("the mirror is full at \(total, privacy: .public) rows (\(reason, privacy: .public)): no older rows are asked for (\(omitted, privacy: .public) older on the Mac)")
        probeNote("the mirror is full at \(total) rows (\(reason)): no older rows are asked for (\(omitted) older on the Mac); \(probeTopRow)")
    }

    /// The replay of an older-rows fetch is in and its rows are counted: did the mirror keep
    /// the rows it brought? The Mac left rows out above the replay (`historyRowsOmitted`), so
    /// the replay held as many as were asked for (`historyRowsAsked`). A mirror that holds
    /// under three quarters of the ones that were new to it pruned them as it parsed: it is
    /// full. (A quarter's slack: a screen the replay did not fill is not a prune. A fetch
    /// that went over the limit by less is followed by one more, which is not kept at all.
    /// A row count read before the replay's own report is put right by that report:
    /// `scrollbarReported`.)
    ///
    /// "Kept" is final at once (counts only grow). "Not kept" is said at the second count, or when
    /// the fallback for a report that never comes is up: the first count heard after the last
    /// batch can be one taken inside the replay (`placeRebuiltRows`), and a mirror taken for full
    /// on it refused the fetch a reader's place was waiting for.
    private func judgeOlderFetch() {
        guard let fetch = olderFetch, fetch.parsed, !replayGate.isReplaying else { return }
        guard !model.isTUI, model.session.historyRowsOmitted > 0, let asked = model.session.historyRowsAsked else {
            olderFetch = nil
            return
        }
        let brought = asked - fetch.rowsBefore, kept = mirrorHistoryRows - fetch.rowsBefore
        guard brought > 0, kept * 4 < brought * 3 else {
            olderFetch = nil
            return
        }
        guard fetch.short || reportOverdue else {
            olderFetch?.short = true
            return
        }
        olderFetch = nil
        mirrorFilled("it kept \(kept) of the \(brought) older rows a fetch brought", asked: asked)
    }

    /// Asks the session for older rows for a place still to be put back; true when it did.
    private func askForOlderRowsToRestore() -> Bool {
        judgeOlderFetch()
        guard !mirrorIsFull, olderFetch?.parsed != true else { return false }
        let before = mirrorHistoryRows
        guard model.session.loadOlderHistory() else { return false }
        olderFetch = (before, false, false)
        return true
    }
    /// The still is the surface's own, in the scroll view: it moves with the rows under a
    /// finger or a deceleration (a still of the page would stand over them).
    private var stillScrolls = false
    /// Where that still's rows belong (content y); it stands there unless the page left them (`coverStill`).
    private var stillTop: CGFloat = 0

    /// A finger, a deceleration or a fling moves the page.
    private var gestureOwnsPage: Bool {
        scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating || fling != nil
    }

    /// Holds the screen at its full rate while a gesture or its coast moves the page.
    private var rateHold: CADisplayLink?

    /// iOS lowers a ProMotion screen's rate as a scroll slows, unless something asks for more.
    /// Output does (`scheduleOutput`'s link); an idle session has nothing that does. In phone
    /// recordings the frames that were dropped are in the slow part of a coast, most of them in
    /// an idle session (verify/terminal-scroll-flood.md). The link draws nothing: it asks for
    /// the rate from the drag's start and ends itself on the first frame the page is at rest.
    private func holdFullRate() {
        guard rateHold == nil else { return }
        let link = CADisplayLink(target: DisplayLinkProxy(owner: self) { [weak self] in
            guard let self, !gestureOwnsPage else { return }
            rateHold?.invalidate()
            rateHold = nil
        }, selector: #selector(DisplayLinkProxy.step(_:)))
        let rate = Float(view.window?.screen.maximumFramesPerSecond ?? 60)
        link.preferredFrameRateRange = CAFrameRateRange(minimum: rate, maximum: rate, preferred: rate)
        link.add(to: .main, forMode: .common)
        rateHold = link
    }

    /// History rows the mirror holds above the terminal's screen.
    private var heldHistoryRows: Int {
        max(0, scrollbar.total - (feedHostRows ?? surface.grid.rows) - originRow)
    }

    /// How many pages of rows are still above the page when the older rows asked for come in
    /// (`TerminalOlderRowsPlan`: counted from where the gesture has the page by then). They
    /// take a round trip and a replay to arrive: asked for a page from the top, a reader
    /// scrolling up reached the top first and waited there.
    static let olderRowsLead: CGFloat = 8

    /// DEBUG A/B (`-CmuxMobileOlderRowsByPlace`): older rows are asked for by where the page is,
    /// as before 2026-12-16, so a hard fling runs into the oldest row held (`carryFlingIntoOlderRows`).
    #if DEBUG
    static let olderRowsByPlace = CommandLine.arguments.contains("-CmuxMobileOlderRowsByPlace")
    #else
    static let olderRowsByPlace = false
    #endif

    /// Asks the session for older rows; true when it did.
    @discardableResult
    private func askForOlderRows(_ why: String, wanting more: Int = 0) -> Bool {
        // Not while a replay is being placed: the rows held are counted from its document.
        // Not for a mirror that is full, nor before the last fetch's rows are counted.
        guard !model.isTUI, !olderFetchOut, rebuild == nil, !replayGate.isReplaying,
              !mirrorIsFull, olderFetch?.parsed != true else { return false }
        let before = mirrorHistoryRows
        guard model.session.loadOlderHistory(holding: heldHistoryRows, wanting: more) else { return false }
        olderFetch = (before, false, false)
        olderFetchOut = true
        olderAskedAt = CACurrentMediaTime()
        sizingLog.notice("older rows asked \(why, privacy: .public): \(Int(self.scrollView.contentOffset.y + self.scrollView.contentInset.top), privacy: .public) pt below the oldest of \(self.scrollbar.total, privacy: .public) rows, at \(Int(self.pageSpeed.speed), privacy: .public) pt/s (pace \(Int(self.pageSpeed.pace), privacy: .public))")
        probeNote(String(format: "older rows asked %@ (off=%.0f, %d rows held) at %.0f pt/s, pace %.0f, wanting %d, a fetch %.0f ms", why, scrollView.contentOffset.y, scrollbar.total, pageSpeed.speed, pageSpeed.pace, more, olderRowsPlan.fetchSeconds * 1000))
        return true
    }

    /// The replay's rows are in and someone holds the page (a finger, a deceleration, a
    /// reader who settled meanwhile): every row is where it was on screen. The reader's rows
    /// are found in the replay (by their text, else by their distance from the end), the
    /// document is measured again, and the offset moves by as much as those rows moved in
    /// it, under the finger. The still over them moves the same way and goes once a frame of
    /// the new rows covers the page.
    private func placeRebuiltRows(late: Bool = false) {
        // The reader's rows are looked for in every row of the replay: read off the main
        // thread, and placed when the read is back (the still stays over the page meanwhile).
        if !late, rebuild != nil, readingMark != nil, !model.isTUI, cell.height > 0, !replayRowsReady() {
            placeAwaitsRows = true
            return
        }
        let total = scrollbar.total
        // The reader's rows, by their own text, in the rows read for this replay.
        var byText: (anchor: TerminalScrollModel.Anchor, rowsRead: Int)?
        if let rebuild, let mark = readingMark, !model.isTUI, cell.height > 0 {
            let reader = rowReader
            // (Looked at, not taken: a place that waits for the next report looks in them again.)
            let screen = replayRows.flatMap { $0.back ? $0.rows : nil }
            let placed = rebuild.olderRows ? mark.rebased(totalRows: total) : mark
            if let hit = measured("place-find", { placed.find(totalRows: total, rowText: { row in
                if let screen, row < screen.count { return screen.rows[row] }
                return reader.text(TerminalAbsoluteRow(row))
            }) }), hit.byText {
                byText = (hit.anchor, screen?.count ?? -1)
            } else if !late, !reportOverdue, let screen, screen.count > total {
                // The terminal holds rows the count at hand leaves out: that count was taken inside
                // the replay and is heard after its last batch (reports come from the renderer's
                // thread, in no order with the feed's batches; the rows were read behind the last
                // batch, so they count every row of the replay). The reader's rows are past the
                // count, and the rows counted from the end would be counted from the wrong end: a
                // page flung up from the newest rows went 247 rows further up mid-deceleration
                // (2,175 rows -> 3,928 of the replay's 4,175). The replay's own report is the next
                // one; the rows read stay for it, and `armReportFallback` ends the wait if none comes.
                probeNote("a report from inside the replay (\(total) of \(screen.count) rows): the rows wait for the next one")
                return
            }
            _ = takeReplayRows()
        }
        rebuildAwaitsReport = false
        readingMarkAwaitsReport = false
        guard let rebuild else { return }
        self.rebuild = nil
        let mark = readingMark
        readingMark = nil
        pendingRestore = nil
        olderRowsAsked = false
        restoredMark = nil
        guard !model.isTUI, cell.height > 0 else {
            updateDocument()
            return
        }
        // By the distance from the end, or where their text was found.
        var rowShift = total - rebuild.total
        var found = "by the end"
        if let byText, let mark {
            // (From the row marked at this reset: a mark kept from an earlier restore has that one's.)
            rowShift = byText.anchor.row - (rebuild.readerRow ?? mark.row)
            found = "by text"
            #if DEBUG
            probePlaced = (Array(mark.rows[mark.anchorIndex..<min(mark.rows.count, mark.anchorIndex + TerminalReadingMark.length)]),
                           byText.anchor.row, byText.rowsRead, total)
            #endif
        }
        let offsetBefore = scrollView.contentOffset.y
        let topRow = rebuild.document.row(atContentY: max(0, offsetBefore), cellHeight: cell.height)
        let topRowY = rebuild.document.contentY(ofRow: topRow, cellHeight: cell.height)
        if case .reading = scroll.state { scroll.shiftRows(by: rowShift) }
        // The old document's rows are gone: measured whole, and the frame placed again by the next present.
        placingRebuild = true
        document = nil
        documentTotal = 0
        outputSinceProbe = true
        presentedRows = nil
        steadyViewport = nil
        placedSinceHold = false
        // (Found by their text: counted from the end they can be other rows.)
        if found == "by text" { heldRowsMoved(by: rowShift) } else { heldRows = nil }
        rowsPlaced()
        rebuildTouched = false
        measured("place-measure") { updateDocument() }
        placingRebuild = false
        guard let document else { return }
        let moved = document.contentY(ofRow: topRow + rowShift, cellHeight: cell.height) - topRowY
        if stillScrolls, freezeView != nil { stillTop += moved }
        #if DEBUG
        probeContentMoved += moved
        #endif
        if scroll.isInteracting {
            // From the offset before the measure: a shorter document clamps it first.
            settingOffset = true
            scrollView.moveContent(by: offsetKeepingTopBounce(from: offsetBefore, moved: moved) - scrollView.contentOffset.y)
            settingOffset = false
            fling?.contentMoved(maxY: maxOffsetY)
            glide?.rowsMoved(by: moved)
        }
        coverStill()
        probeNote(String(format: "rows placed under the page: %d rows -> %d, the reader's %@ (%+d rows, %+.0f pt), off %.0f -> %.0f, state=%@; %@",
                         rebuild.total, total, found, rowShift, moved, offsetBefore, scrollView.contentOffset.y,
                         String(describing: scroll.state), probeTopRow))
        probeRebuild("placed")
        updateViewport(visibleMinY: scrollView.contentOffset.y, force: true)
        surface.setNeedsTerminalDraw()
        applyScroll()
        if rebuild.olderRows { carryFlingIntoOlderRows() }
    }

    /// How long after a fling ran into the oldest row held it still goes on into the rows that
    /// came, seconds (UIKit's spring is back at that row by then, and the reader saw a stop), and
    /// the least speed worth going on with, pt/s.
    static let flingCarrySeconds: CFTimeInterval = 0.45
    static let flingCarrySpeed: CGFloat = 400

    /// The rows a fling ran out of are in while UIKit still springs the page back from the row
    /// that was the oldest: the fling goes on into them at the speed it has left, instead of
    /// coming to rest at a row that is not the start of the history.
    private func carryFlingIntoOlderRows() {
        guard let hit = topEdgeHit, scrollView.isDecelerating, !scrollView.isTracking, fling == nil, glide == nil else { return }
        let elapsed = CACurrentMediaTime() - hit.at
        let speed = hit.speed * CGFloat(pow(0.998, elapsed * 1000))
        guard elapsed < Self.flingCarrySeconds, speed < -Self.flingCarrySpeed,
              scrollView.contentOffset.y > -scrollView.contentInset.top + cell.height else { return }
        topEdgeHit = nil
        // The spring ends where the page is (it would end at the row that was the oldest).
        endingSpring = true
        settingOffset = true
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        settingOffset = false
        endingSpring = false
        scrollView.gestureBegan()
        sizingLog.notice("scroll: the fling goes on into the older rows at \(Int(speed), privacy: .public) pt/s, \(Int(elapsed * 1000), privacy: .public) ms after it ran out of rows")
        probeNote(String(format: "the fling goes on into the older rows at %.0f pt/s, %d ms after it ran out of rows", speed, Int(elapsed * 1000)))
        fling(velocity: speed)
    }

    /// The replay's last report can reach the main thread before its last batch is heard of, and an
    /// idle terminal sends no other: the rows are placed with the count at hand then. Without
    /// this the place waited for the held frame's cap (1.5 s).
    private func armReportFallback() {
        reportOverdue = false
        // (This replay's own: a reset since then has its replay and its fallback to come.)
        let epoch = replayRowsEpoch
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, !self.replayGate.isReplaying, self.replayRowsEpoch == epoch else { return }
            self.reportOverdue = true
            self.judgeOlderFetch()
            self.puttingReaderBack {
                if self.rebuildAwaitsReport {
                    self.probeNote("no report after the replay: rows placed with the count at hand")
                    self.placeRebuiltRows()
                } else if self.readingMarkAwaitsReport {
                    self.restoreReadingMark()
                    self.updateDocument()
                    self.applyScroll()
                }
            }
        }
    }

    /// The fallback's time is up: a place no longer waits for the replay's own report (`placeRebuiltRows`).
    private var reportOverdue = false
    /// The mirror was reset and no row count of the new one has been heard (`scrollbarReported`).
    private var reportAcrossReset = false
    /// The row counts of the last half second's reports, oldest first, in today's numbering
    /// (a prune moves them with the rows): how fast rows come, for the rows that came between
    /// two reports (`TerminalHistoryPrune.prunedRows`).
    private var totalsLately: [(time: CFTimeInterval, total: Int)] = []
    /// Rows that came since the last report, by the rate of the last half second.
    private var appendedSinceLastReport: Int {
        guard let first = totalsLately.first, let last = totalsLately.last, last.time - first.time >= 0.05 else { return 0 }
        let rate = Double(last.total - first.total) / (last.time - first.time)
        return max(0, Int((rate * (CACurrentMediaTime() - last.time)).rounded()))
    }
    /// Row pairs read as their viewport was asked for, newest last: the first row's number and
    /// the two rows' text. A prune read while a request is out is checked against them (`verifiedPrune`).
    private var pruneWitnesses: [(row: Int, pair: String)] = []
    /// How far from where a witness row should be it is looked for (rows).
    private static let pruneSlackRows = 24
    /// Fewer rows than any grid's full mirror holds (8 MiB is about sixteen pages, a page of a
    /// wide grid 215 rows): below it no prune is near and nothing is read for one.
    private static let pruneWatchRows = 2000

    /// Keeps a pair of rows from the middle of the viewport just asked for, unless one kept
    /// earlier is still in its middle half. One short read under Ghostty's lock (a second when
    /// the pair says too little), and only where a prune can come: a finger's page otherwise
    /// reads nothing there (`updateDocument`).
    private func keepPruneWitnesses(top: Int) {
        let rows = surface.grid.rows
        guard rows >= 8, mirrorIsFull || scrollbar.total >= Self.pruneWatchRows else { return }
        let middle = (top + rows / 4)...(top + rows - rows / 4 - 2)
        guard !pruneWitnesses.contains(where: { middle.contains($0.row) }) else { return }
        for y in [rows / 2 - 1, rows / 2 - 4] {
            guard let pair = surface.viewportPairText(y), Self.tellsRowsApart(pair) else { continue }
            pruneWitnesses.append((row: top + y, pair: pair))
            break
        }
        if pruneWitnesses.count > 6 { pruneWitnesses.removeFirst(pruneWitnesses.count - 6) }
    }

    /// Whether a pair of rows can place itself: some text, and not one line twice.
    private static func tellsRowsApart(_ pair: String) -> Bool {
        let lines = pair.split(separator: "\n", omittingEmptySubsequences: false)
        if lines.count == 2, lines[0] == lines[1] { return false }
        return pair.reduce(0) { $0 + ($1.isWhitespace ? 0 : 1) } >= 8
    }

    /// The rows a prune took, checked against rows read before it. `estimate` comes from the
    /// row counts (`TerminalHistoryPrune.prunedRows` with a request out) and can be a few rows
    /// off: the rows appended between two reports are not known. Ghostty's viewport is put
    /// where the page's rows are by the estimate (the request that follows asks for that row
    /// or one beside it), and a witness row is looked for around where it should be: the
    /// distance is the estimate's error. No witness in the viewport: the estimate stands.
    private func verifiedPrune(_ estimate: Int, shrink: Int) -> Int {
        let last = surface.grid.rows - 2
        guard !pruneWitnesses.isEmpty, last > 0, viewportTop >= estimate else { return estimate }
        let top = viewportTop - estimate
        surface.scroll(toRow: top, named: viewportTop)
        // (Each pair of the viewport is read once at most, whatever the witnesses.)
        var read: [Int: String] = [:]
        func pair(at y: Int) -> String {
            if let known = read[y] { return known }
            let text = surface.viewportPairText(y) ?? "\u{0}"
            read[y] = text
            return text
        }
        for step in 0...(2 * Self.pruneSlackRows) {
            let delta = step % 2 == 0 ? step / 2 : -(step + 1) / 2
            guard estimate - delta >= shrink else { continue }
            for witness in pruneWitnesses.reversed() {
                let y = witness.row - estimate - top + delta
                guard y >= 0, y <= last, pair(at: y) == witness.pair else { continue }
                if delta != 0 { probeNote("a prune of \(estimate) rows by the counts is \(estimate - delta) by the rows read") }
                return estimate - delta
            }
        }
        probeNote("a prune of \(estimate) rows by the counts: no row read before it is in the viewport")
        return estimate
    }

    /// The replay's rows as text, for the search that puts a reader back on theirs: read off the
    /// main thread (`TerminalSurfaceView.readScreenRows`). Nil: not asked for since the reset.
    private var replayRows: (back: Bool, rows: TerminalScreenRows?)?
    /// Counts resets: a read that comes back after the next one is the last mirror's.
    private var replayRowsEpoch = 0
    /// The place is due and waits for the rows alone.
    private var placeAwaitsRows = false

    /// Whether the replay's rows are at hand; asks for them otherwise (once), and the place
    /// that waits for them (`placeAwaitsRows`) is put back when they come.
    private func replayRowsReady() -> Bool {
        if let asked = replayRows { return asked.back }
        let epoch = replayRowsEpoch
        replayRows = (false, nil)
        let asked = surface.readScreenRows { [weak self] rows in
            guard let self, self.replayRowsEpoch == epoch, self.replayRows?.back == false else { return }
            self.replayRows = (true, rows)
            #if DEBUG
            if self.heardMidReplayReport(rows: rows?.count ?? 0) { return }
            #endif
            guard self.placeAwaitsRows else { return }
            self.puttingReaderBack {
                if self.rebuildAwaitsReport {
                    self.placeRebuiltRows()
                } else if self.readingMarkAwaitsReport {
                    self.restoreReadingMark()
                    self.updateDocument()
                    self.applyScroll()
                }
            }
        }
        if !asked { replayRows = (true, nil) }
        return !asked
    }

    #if DEBUG
    /// The bench's (`TerminalScrollProbe.midReplay`): the person types, or taps Jump to bottom, while
    /// a replay under a reader at rest is on its way to the page. Once.
    private func benchGoesToThePrompt() {
        guard let probe = TerminalScrollProbe.shared, let how = probe.midReplay, readingMark != nil, scroll.isFollowing else { return }
        probe.midReplay = nil
        probeCount("bench-mid-replay-\(how)")
        if how == "type" { revealCursorForInput() } else { scrollToBottom(animated: true) }
    }

    /// The bench's (`TerminalScrollProbe.midReplayReports`): the rows read for a replay are back
    /// (`rows` of them, counted off the main thread), someone holds the page, and the screen hears
    /// the count of the replay's first 7/8 now, as a report taken inside the replay and heard
    /// after its last batch. The count it had, when that was the replay's own already, is heard
    /// again behind it, as the replay's own comes behind one from inside. True when it was heard.
    private func heardMidReplayReport(rows: Int) -> Bool {
        guard rebuildAwaitsReport, !reportOverdue, let rebuild, rows > rebuild.total,
              TerminalScrollProbe.shared?.handsMidReplayReport() == true else { return false }
        let heard = scrollbar
        let part = rebuild.total + (rows - rebuild.total) * 7 / 8
        guard part > rebuild.total, part < rows else { return false }
        probeNote("bench: a report from inside the replay, \(part) of \(rows) rows (heard so far: \(heard.total))")
        scrollbarReported(total: part, offset: max(0, part - heard.visible), visible: heard.visible)
        if heard.total > part {
            DispatchQueue.main.async { [weak self] in
                // (Unless the terminal's next report came first.)
                guard let self, self.scrollbar.total == part else { return }
                self.scrollbarReported(total: heard.total, offset: heard.offset, visible: heard.visible)
            }
        }
        return true
    }
    #endif

    /// The rows read for this replay, once. Nil when the read is not back and a deadline places
    /// the reader now: by the rows that can be read one by one (near the screen) and the end's
    /// shift then, never by a read of every row on the main thread.
    private func takeReplayRows() -> TerminalScreenRows? {
        defer {
            replayRows = nil
            placeAwaitsRows = false
        }
        return replayRows.flatMap { $0.back ? $0.rows : nil }
    }

    /// The reset being replayed is an older-rows fetch's (its rows are counted from the end).
    private var rebuildBroughtOlderRows = false
    /// A place is waiting and the replay that places it is in (or overdue).
    private var restoreDue: Bool { readingMark != nil || (pendingRestore != nil && !olderRowsAsked) }

    /// The reset's replay is parsed: put a reader back on their rows.
    private func restoreReadingMark(late: Bool = false) {
        // As `placeRebuiltRows`: a place inside the rows replayed waits for the rows' text.
        if !late, !model.isTUI, !scrollView.isTracking, !scrollView.isDecelerating, (pendingRestore?.mark ?? readingMark) != nil {
            if !replayRowsReady() {
                placeAwaitsRows = true
                return
            }
            // As `placeRebuiltRows`: the rows read count every row of the replay, and a count below
            // them was taken inside it. A place judged on it is taken for one above the rows
            // replayed: older rows were asked for again, or (a mirror taken for full) the reader
            // was put on the oldest row. The replay's own report is the next one; the rows stay
            // for it, and the fallback ends the wait.
            if !reportOverdue, let screen = replayRows?.rows, screen.count > scrollbar.total {
                probeNote("a report from inside the replay (\(scrollbar.total) of \(screen.count) rows): the place waits for the next one")
                return
            }
        }
        let pending = pendingRestore ?? readingMark.map { TerminalScrollRestore(mark: $0, fromEnd: rebuildBroughtOlderRows) }
        readingMark = nil
        pendingRestore = nil
        olderRowsAsked = false
        readingMarkAwaitsReport = false
        guard var restore = pending, !model.isTUI, !scrollView.isTracking, !scrollView.isDecelerating else {
            if pending != nil { probeNote("place DROPPED: the replay landed \(scrollView.isTracking ? "under a finger" : "mid-deceleration") (state=\(scroll.state))") }
            return
        }
        let total = scrollbar.total
        let reader = rowReader
        // Every row of the replay, read once (the whole-screen read is not
        // clamped to the grid; round 9): the rows far from the end are found
        // by their text too, so output during the drop cannot push the reader
        // down (T-LIFE-09/15). Rows past the read's trimmed end use the reader.
        let read = takeReplayRows()
        let screen = total >= restore.mark.rowsFromEnd ? read : nil
        guard let anchor = measured("restore-find", { restore.replayed(totalRows: total, rowText: { row in
            if let screen, row < screen.count { return screen.rows[row] }
            return reader.text(TerminalAbsoluteRow(row))
        }, loadOlder: { self.askForOlderRowsToRestore() }) }) else {
            // The reader is above the rows replayed: the older rows' replay
            // (a reset) comes back here.
            pendingRestore = restore
            olderRowsAsked = true
            let fromEnd = restore.mark.rowsFromEnd
            let loads = restore.olderLoads
            sizingLog.notice("reading mark \(fromEnd, privacy: .public) rows from the end, above the \(total, privacy: .public) replayed: older rows asked (\(loads, privacy: .public))")
            probeNote("place \(fromEnd) rows from the end is above the \(total) replayed: older rows asked again (\(loads))")
            return
        }
        let placed = restore.mark
        sizingLog.notice("reading mark restored row \(placed.row, privacy: .public) -> \(anchor.row, privacy: .public) of \(total, privacy: .public)")
        probeNote("place restored: row \(placed.row) -> \(anchor.row) of \(total)")
        probeRebuild("placed")
        #if DEBUG
        probePlaced = (Array(placed.rows[placed.anchorIndex..<min(placed.rows.count, placed.anchorIndex + TerminalReadingMark.length)]),
                       anchor.row, screen?.count ?? -1, total)
        #endif
        if let held = heldRows { heldRowsMoved(by: anchor.row - held.readerRow) }
        rowsPlaced()
        scroll.restoreReading(anchor)
        restoredMark = (placed, anchor)
    }

    /// Where the reader is, for the tab's next host when the warm set cools
    /// this one: nil while following the prompt (the next host follows too)
    /// and in a full-screen app, which has no scrollback.
    func scrollPlace() -> TerminalScrollPlace? {
        if let pendingRestore { return pendingRestore.place }
        if let readingMark { return TerminalScrollPlace(mark: readingMark) }
        guard !model.isTUI, cell.height > 0, let anchor = readingAnchor() else { return nil }
        let reader = rowReader
        return TerminalReadingMark(anchor: anchor, totalRows: scrollbar.total) { reader.text(TerminalAbsoluteRow($0)) }
            .map { TerminalScrollPlace(mark: $0) }
    }

    /// The tab's previous host kept the reader's place: the first replay puts
    /// them back (asking for older rows when it holds too few).
    func restoreScrollPlace(_ place: TerminalScrollPlace) {
        pendingRestore = TerminalScrollRestore(place: place)
    }

    /// The person took the page (a drag, typing, Jump to bottom): a place
    /// still waiting for its replay is dropped.
    private func dropPendingRestore() {
        guard pendingRestore != nil else { return }
        pendingRestore = nil
        olderRowsAsked = false
        // The rows read for that place (every row's text) go with it, unless a rebuild's place still waits for them.
        if rebuild == nil {
            replayRows = nil
            placeAwaitsRows = false
        }
        sizingLog.notice("reading mark dropped: the person moved the page")
    }

    /// Typing and Jump to bottom go to the prompt: the rows marked at a reset whose replay is still
    /// coming in are not where the person wants to be either. (Kept, the replay's report put
    /// the page back on them after the key or the tap.)
    private func dropReadersPlace() {
        dropPendingRestore()
        guard readingMark != nil else { return }
        readingMark = nil
        readingMarkAwaitsReport = false
        restoredMark = nil
        // (The rows read for it, as in `dropPendingRestore`.)
        if rebuild == nil {
            replayRows = nil
            placeAwaitsRows = false
        }
        sizingLog.notice("reading mark dropped: the person went to the prompt")
        probeNote("place DROPPED: the person went to the prompt during a replay (state=\(scroll.state))")
    }

    /// The rows at the top of the page while the reader is away from the
    /// prompt, whatever the scroll state; nil while following (or within
    /// `followSlackRows` of the bottom mid-gesture).
    private func readingAnchor() -> TerminalScrollModel.Anchor? {
        switch scroll.state {
        case .following:
            return nil
        case .reading(let reading):
            return reading
        case .interacting:
            guard let document, scrollView.contentOffset.y < maxOffsetY - TerminalScrollModel.followSlackRows * cell.height else { return nil }
            return TerminalScrollModel.anchor(offsetY: scrollView.contentOffset.y, layout: document, rowHeight: cell.height)
        }
    }

    /// The last mark restored and where it put the reader; reused when another
    /// reset comes before the reader moves (V3-1: a second reset read the
    /// rows at a misplaced restore, found them blank, and left a black page).
    private var restoredMark: (mark: TerminalReadingMark, anchor: TerminalScrollModel.Anchor)?

    /// At a reset: where the reader is, from the rows on screen, whatever the
    /// scroll state. Mid-fling or mid-drag counts too (V3-3: a drop during a
    /// fling lost the place, since only a settled reader was marked); a fling
    /// stops so the restore can land. Near the bottom, nothing: follow.
    private func markReadingPosition() {
        // A place still waiting for its replay (handed over, or older rows
        // asked for) is the reader's: this replay places it.
        guard !model.isTUI, readingMark == nil, pendingRestore == nil, cell.height > 0 else { return }
        // Mid Jump to bottom: the reader asked for the bottom, not the row
        // the glide was passing.
        if glide?.edge == .bottom {
            stopGlide(thenFollow: true)
            restoredMark = nil
            return
        }
        // Mid jump to the first row: the rows it was passing are where the reader is now.
        if glide != nil {
            stopGlide()
            scroll.settled(offsetY: scrollView.contentOffset.y, bottomOffsetY: maxOffsetY, layout: document, rowHeight: cell.height)
        }
        guard let anchor = readingAnchor() else {
            restoredMark = nil
            return
        }
        // A fling or a deceleration goes on: the replay's rows are put under it (`placeRebuiltRows`).
        if let restored = restoredMark, restored.anchor == anchor {
            // Nothing moved since the last restore: the same rows, not the
            // ones a misplaced restore put on screen.
            readingMark = restored.mark
        } else if anchor.row + TerminalReadingMark.rowsAfter > scrollbar.total - surface.grid.rows, let screen = surface.screenRowTexts() {
            // Rows near the end are addressed from the end, by the scrollbar's last report: output
            // parsed since that report has moved them, and each read as a row further down (a
            // line of three rows arrived, and the reader came back from the rebuild one line
            // off). The whole-screen read numbers every row from the first.
            readingMark = TerminalReadingMark(anchor: anchor, totalRows: scrollbar.total) { $0 < screen.count ? screen.rows[$0] : "" }
        } else {
            let reader = rowReader
            readingMark = TerminalReadingMark(anchor: anchor, totalRows: scrollbar.total) { reader.text(TerminalAbsoluteRow($0)) }
        }
        restoredMark = nil
        sizingLog.notice("reading mark row \(anchor.row, privacy: .public) of \(self.scrollbar.total, privacy: .public): \(self.readingMark == nil ? "none" : "kept", privacy: .public)")
    }

    /// The replay gate's own deadline (V3-2): the document is never left
    /// ungrown past it, held frame or not.
    private func armReplayDeadline() {
        DispatchQueue.main.asyncAfter(deadline: .now() + TerminalReplayGate.deadline) { [weak self] in
            guard let self, self.replayGate.expireIfOverdue(at: CACurrentMediaTime()) else { return }
            sizingLog.notice("replay gate expired at its deadline")
            self.probeNote("replay gate expired at its deadline (2 s)")
            self.model.mirrorPlaced()
            self.outputSinceProbe = true
            self.originScanDue = true
            self.puttingReaderBack {
                if self.rebuildKeepsPage {
                    self.placeRebuiltRows(late: true)
                } else {
                    self.rebuild = nil
                    self.updateDocument()
                    if self.restoreDue {
                        self.restoreReadingMark(late: true)
                        self.updateDocument()
                    }
                }
                self.applyScroll()
            }
            if let held = self.freezeView, !self.restorePending { self.releaseHeldFrameAtCap(ObjectIdentifier(held), recover: true) }
        }
    }

    /// Ghostty parsed a batch (`raw` session bytes).
    private func outputProcessed(_ raw: Int) {
        pacer.finished()
        feedInFlightBytes = 0
        // (Here too: the last batch is in flight when the pump finds the queue empty.)
        if output.isEmpty { readerDrained() }
        probeCount("batch")
        // A full-screen app taller than the phone (the Mac's rows as of the
        // bytes fed, `feedHostRows`), or partly under the keyboard: keep its
        // cursor row on screen.
        let areaRows = tuiGridHold.rows(page: tuiRows)
        if model.isTUI, tuiRowShift > 0 || (feedHostRows ?? 0) > areaRows
            || tuiKeyboardLift > 0 || tuiClip.bounds.height < CGFloat(areaRows) * cell.height - 0.5 {
            applyTUIPlacement()
        }
        firstEcho.processed()
        #if DEBUG
        devProbe?.processed()
        // Every parsed byte, the reset and replay the gate holds included:
        // the bench's echo and drain offsets count them (fleet bench
        // 2026-10-26: a 2-byte gap read idle echo as 413 ms, drain as -1).
        if let probe = TerminalBenchProbe.shared, probe.counts(self) { probe.outputProcessed(raw) }
        #endif
        let replayDone = replayGate.parsed(raw)
        finder.outputArrived()
        if replayGate.isReplaying {
            // A reset's replay is still being fed: no layout, no frame swap
            // until all of it is parsed (user report 2026-10-14).
            outputSinceProbe = true
            if output.isEmpty { stopOutputLink() }
            return
        }
        if replayDone {
            // The Mac's grid is parsed: the area takes the page's rows now,
            // behind the held frame, which the next present lets go (or the
            // replay's rows, while the page's own answer is still coming).
            surface.replayParsed()
            gridReplayed()
            model.mirrorPlaced()
            if let started = replayStartedAt {
                sizingLog.notice("replay done bytes=\(self.replayBytes, privacy: .public) ms=\(Int((CACurrentMediaTime() - started) * 1000), privacy: .public)")
                probeNote("replay parsed: \(replayBytes) bytes, \(Int((CACurrentMediaTime() - started) * 1000)) ms after its reset (state=\(scroll.state))")
                probeRebuild("parsed", bytes: replayBytes)
                if rebuildBroughtOlderRows, olderAskedAt > 0 {
                    let seconds = CACurrentMediaTime() - olderAskedAt
                    olderAskedAt = 0
                    olderRowsPlan.fetched(in: seconds)
                    sizingLog.notice("older rows in \(Int(seconds * 1000), privacy: .public) ms after they were asked for (\(self.replayBytes, privacy: .public) bytes; the reset after \(Int((started - (CACurrentMediaTime() - seconds)) * 1000), privacy: .public) ms)")
                    probeNote("older rows in \(Int(seconds * 1000)) ms after they were asked for")
                }
                replayStartedAt = nil
            }
            outputSinceProbe = true
            #if DEBUG
            if TerminalScrollProbe.shared?.midReplay == "type" { benchGoesToThePrompt() }
            #endif
            // Ghostty's next scrollbar report has the replay's row count.
            if restoreDue { readingMarkAwaitsReport = true }
            originScanDue = true
            if rebuildKeepsPage {
                // Someone holds the page: the rows go under it once the report has their count.
                rebuildAwaitsReport = true
            } else {
                rebuild = nil
                updateDocument()
            }
            olderFetch?.parsed = true
            if rebuildAwaitsReport || readingMarkAwaitsReport || olderFetch != nil { armReportFallback() }
            // The rows' text for the search, asked for now: it is read while the report comes.
            if (rebuildAwaitsReport && readingMark != nil) || readingMarkAwaitsReport { _ = replayRowsReady() }
            probeNote(String(format: "replay laid out: state=%@ off=%.0f of %.0f, %d rows, restore %@; %@", String(describing: scroll.state), scrollView.contentOffset.y, maxOffsetY, scrollbar.total, readingMarkAwaitsReport ? "at the next report" : "none", probeTopRow))
            // The mirror was reset and replayed: an open find searches the new rows.
            finder.rowsReplaced()
            #if DEBUG
            if TerminalScrollProbe.shared?.midReplay == "jump", readingMarkAwaitsReport { benchGoesToThePrompt() }
            #endif
        }
        if freezeView != nil, raw > Self.mirrorReset.count || replayDone, measured("replay-has-content", { replayHasContent() }) {
            // The replay is parsed and draws something: drop the held frame on
            // the next present (or after one more batch, whichever comes first).
            freezeBatches += 1
            // A full-screen app's area swaps with the still on a present
            // (surfacePresented), once Ghostty has drawn the new grid.
            if freezeBatches >= 2, !(areaSwapPending && model.isTUI), heldFrameMayGo() { unfreeze() }
        }
        if raw > Self.mirrorReset.count { model.liveOutputDrawn() }
        outputSinceProbe = true
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") { NSLog("mobileterm processed %@", debugState) }
        #endif
        if refreshAfterTUI, !model.isTUI {
            // The switch back from the alternate screen is processed by
            // now: ask for the primary screen's viewport and its report.
            refreshAfterTUI = false
            surface.scrollToActiveArea()
        }
        if scrollbar.total == 0 { scrollbar = (surface.grid.rows, 0, surface.grid.rows) }
        updateDocument()
        continueAfterBatch()
    }

    private func surfaceEvent(_ event: TerminalSurfaceEvent) {
        switch event {
        case .scrollbar(let total, let offset, let visible):
            #if DEBUG
            if benchReportsWait { return }
            #endif
            measured("scrollbar") { scrollbarReported(total: total, offset: offset, visible: visible) }
        case .cellSize:
            view.setNeedsLayout()
            if model.isTUI { finder.rowsReplaced() }
        case .bell:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .hoverLink:
            // The surface keeps it for its own probe (`hyperlinks(at:)`).
            break
        }
    }

    private func scrollbarReported(total: Int, offset: Int, visible: Int) {
        let previous = scrollbar
        // The new report first: the shift below scrolls the page, and the
        // viewport check it runs must see Ghostty's viewport in the new
        // numbering (in the old one, a followed end looked far below the
        // rows on screen and was asked to move into the scrollback).
        scrollbar = (total, offset, visible)
        viewportTracker.report()
        // The first count of a new mirror: `previous` is the last mirror's, and fewer rows than it
        // had are not rows pruned (a reattach's replay, a resize's re-wrap: read as a prune, the
        // mirror was taken for full and no older rows were asked for again).
        let acrossReset = reportAcrossReset
        reportAcrossReset = false
        judgeOlderFetch()
        if !model.isTUI, !replayGate.isReplaying, !rebuildAwaitsReport, !acrossReset {
            let rows = max(1, surfaceRows)
            // A prune read with a request out (the page in motion): the viewport pinned before
            // and after. (After a clear and reprint it is at the end: `ESC[3J` takes the rows a
            // pinned viewport stood on. A reflow's shrink comes with other columns.)
            // (Before: or followed, and was asked for a row since.)
            let pinned = (previous.offset < previous.total - rows || !surface.newestRowsRequested) && offset < total - rows
            let byCounts = TerminalHistoryPrune.prunedRows(previousTotal: previous.total, previousOffset: previous.offset,
                                                           total: total, offset: offset, requestedTop: viewportTop, rows: rows,
                                                           appendedLately: pinned && reportColumns == surface.grid.columns ? appendedSinceLastReport : nil,
                                                           earlierTops: recentTops.filter { $0 >= 0 },
                                                           endRequested: surface.newestRowsRequested)
            let guessed = previous.offset != viewportTop && pinned
            // The frame on screen stood in the rows that went: there is nothing of it to move
            // (shifted all the same, the page stood a page of rows above its document's top).
            let underPage = (guessed || surface.newestRowsRequested) && (byCounts ?? 0) > max(0, presentedTop)
            if let pruned = byCounts, !underPage {
                // By the counts, then by the rows.
                historyPruned(guessed ? verifiedPrune(pruned, shrink: previous.total - total) : pruned)
            } else if total < previous.total, total > rows, underPage || (offset == 0 && previous.offset < previous.total - total) {
                // The viewport stood in the rows that were pruned (a reader on the mirror's
                // oldest rows) and is at its first row now: the prune has no count (the rows
                // written meanwhile are in the total's change), and no row has the number it had.
                #if DEBUG
                TerminalScrollProbe.shared?.rowsReset()
                probeCount("rows-renumbered")
                probeNote("the rows under the page were pruned: \(previous.total) rows -> \(total), the viewport from row \(previous.offset) to the first; \(probeTopRow)")
                #endif
                pruneWitnesses = []
                // (A clear takes most of the rows; a reflow comes with other columns.)
                if total * 2 >= previous.total, reportColumns == surface.grid.columns {
                    mirrorFilled("the rows under the page were pruned for newer ones")
                }
            }
            // A clear: the mirror holds a fraction of the rows it was full at. Or it was not
            // full: it holds the rows the fetch that said so asked for (their count came late).
            if let full = mirrorFull, total * 2 < full.rows || mirrorHistoryRows >= (full.asked ?? .max) {
                mirrorFull = nil
                probeNote("the mirror is not full: \(total) rows (full at \(full.rows), a fetch asked for \(full.asked ?? -1))")
            }
        }
        if offset == total - max(1, surfaceRows) { newestTop = offset }
        // (Fewer rows than the last count has, with no prune read: a clear, a renumbering. From anew.)
        let now = CACurrentMediaTime()
        if let last = totalsLately.last, total < last.total { totalsLately = [] }
        totalsLately.append((time: now, total: total))
        totalsLately.removeAll { $0.time < now - 0.5 }
        reportColumns = surface.grid.columns
        let restoring = readingMarkAwaitsReport
        if rebuildAwaitsReport {
            puttingReaderBack { placeRebuiltRows() }
        } else if restoring {
            puttingReaderBack {
                restoreReadingMark()
                updateDocument()
                applyScroll()
            }
        } else {
            updateDocument()
        }
        if restoring { probeNote(String(format: "after the replay's report: state=%@ off=%.0f of %.0f, %d rows; %@", String(describing: scroll.state), scrollView.contentOffset.y, maxOffsetY, total, probeTopRow)) }
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") { NSLog("mobileterm scrollbar %@", debugState) }
        #endif
        if placesFromReport, !model.isTUI { place(atRow: offset) }
        // Whatever moved Ghostty's viewport (a request, a cursor probe
        // restoring an older row), it must cover the visible rows; a
        // report that leaves them uncovered asks again. Without this, a
        // reattach replay left the probe's restore at row 0 while the
        // screen showed the bottom: a blank page.
        updateViewport(visibleMinY: scrollView.contentOffset.y)
    }

    // MARK: Held frame (R2-3)

    /// `ESC c`: the session resets the mirror before a replay (a resize, a reattach).
    static let mirrorReset = TerminalReclaimHold.reset

    /// Holds what is on screen until the replay after a reset is drawn. Only
    /// once the page has drawn something (the first attach has nothing to hold).
    /// `pageWide`: the app is leaving the alternate screen (its replay or the
    /// event at hand turns it off): the area is about to be hidden, so the
    /// still is of the whole page.
    private func freezeLastFrame(pageWide: Bool = false) {
        guard freezeView == nil, view.window != nil, document != nil || model.isTUI else { return }
        // A finger or a deceleration moves the rows: the still is the surface's own, in the scroll
        // view, so it moves with them (a still of the page stood over the moving rows and showed
        // an older position, user report 2026-10-14; with none, the page was blank until the
        // replay was in, Aziz 2026-12-15).
        if !model.isTUI, gestureOwnsPage {
            guard let snapshot = measured("hold-frame-snapshot", { surface.snapshotView(afterScreenUpdates: false) }) else { return }
            snapshot.isUserInteractionEnabled = false
            snapshot.frame = surface.frame
            scrollView.insertSubview(snapshot, aboveSubview: surface)
            stillScrolls = true
            stillTop = snapshot.frame.minY
            holdStill(snapshot)
            return
        }
        // A full-screen app's frame is its area alone: the rest of the page
        // (the composer's glass, the key row) stays live above the backing,
        // and a still of the whole page cost 10-15 ms on the frame the
        // keyboard stopped (the held replay's reset, step f97802b9).
        let areaStill = model.isTUI && !pageWide && !output.leavesAlternateScreen
        let source: UIView = areaStill ? tuiHost : view
        // The grid's host, whose height is the grid's (not the clip's, which
        // animates with the keyboard: a still of it mid-animation is drawn at
        // the clip's end size, its grid a few points off the moving composer),
        // widened by the side padding a panned or wider surface reaches into.
        let wide = CGRect(x: -Self.sidePadding, y: 0, width: tuiHost.bounds.width + 2 * Self.sidePadding, height: tuiHost.bounds.height)
        guard let snapshot = measured("hold-frame-snapshot", {
            areaStill ? tuiHost.resizableSnapshotView(from: wide, afterScreenUpdates: false, withCapInsets: .zero)
                : view.snapshotView(afterScreenUpdates: false)
        }) else { return }
        snapshot.isUserInteractionEnabled = false
        if source === view {
            snapshot.frame = view.bounds
            view.insertSubview(snapshot, belowSubview: bottomBacking)
        } else {
            // In the grid's own host, where it was taken, top-pinned with it:
            // the host stands at the toolbar's edge while the composer moves.
            snapshot.frame = wide
            snapshot.autoresizingMask = [.flexibleBottomMargin]
            tuiHost.addSubview(snapshot)
        }
        holdStill(snapshot)
    }

    /// `snapshot` is in place: it stands until the replay is drawn, or its cap.
    private func holdStill(_ snapshot: UIView) {
        // On screen before Ghostty can present the replay: its renderer
        // presents on its own thread, and a present that beat this pass's
        // commit showed the new grid in the old area for a frame (htop's
        // first show, a source frame of 5 ms).
        measured("hold-frame-flush") { CATransaction.flush() }
        freezeView = snapshot
        // A reader's rows are the same rows after the rebuild (the newest screen of them can be
        // drawn over). A place still waited for is not the one on screen.
        heldRows = nil
        if !model.isTUI, pendingRestore == nil, let reader = readingAnchor(), let shown = presentedRows {
            let settled = scrollbar.total - (feedHostRows ?? surface.grid.rows) - presentedTop
            heldRows = HeldRows(rows: TerminalHeldRows(rows: Array(shown.prefix(max(0, settled))), top: presentedTop),
                                readerRow: reader.row, columns: surface.grid.columns)
        }
        #if DEBUG
        freezeCount &+= 1
        // The rows the area shows as the still is taken (the Mac's new grid
        // may be applied already: its change comes before the reset).
        freezeRows = cell.height > 0 ? Int((tuiHeight.constant / cell.height).rounded()) : 0
        #endif
        #if DEBUG
        heldCommitted = true
        #endif
        freezeBatches = 0
        placedSinceHold = false
        // A TUI's replay at a new size can be an empty alternate screen until
        // the program repaints (R3-2: `top` waits for its 1 s tick); the held
        // frame waits for that, but never longer than this.
        freezeStarted = CACurrentMediaTime()
        let held = ObjectIdentifier(snapshot)
        // The still itself, not its address: the next still is often allocated where this one
        // was, and this cap then ended that one's replay 1.5 s after an earlier reset, half parsed
        // (rebuild after rebuild at the top of a long history: the reader was put thousands of rows off).
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.freezeCap) { [weak self, weak snapshot] in
            guard let self, let snapshot, self.freezeView === snapshot else { return }
            if self.replayGate.isReplaying {
                self.replayGate.expire()
                self.model.mirrorPlaced()
                self.outputSinceProbe = true
                self.originScanDue = true
                if self.rebuildKeepsPage {
                    self.rebuildAwaitsReport = true
                } else {
                    self.rebuild = nil
                    self.updateDocument()
                }
            }
            self.puttingReaderBack {
                if self.rebuildAwaitsReport {
                    self.placeRebuiltRows(late: true)
                } else if self.restoreDue {
                    self.restoreReadingMark(late: true)
                    self.updateDocument()
                    self.applyScroll()
                }
            }
            self.releaseHeldFrameAtCap(held, recover: true)
        }
    }

    /// The held frame at its cap (termqa N1): it goes only once the frame
    /// placed covers the rows the page shows, else the frame is placed again
    /// (by the report, or asked for) and the held frame stays until a
    /// present releases it (`heldFrameMayGo`) or `coverCap` passes.
    private func releaseHeldFrameAtCap(_ held: ObjectIdentifier, recover: Bool) {
        guard let view = freezeView, ObjectIdentifier(view) == held else { return }
        let elapsed = CACurrentMediaTime() - freezeStarted
        guard !model.isTUI, cell.height > 0, surfaceRows > 0, let document else {
            unfreeze()
            return
        }
        let visible = visibleRowRange
        if TerminalHeldFrame.releasesAtCap(isAlternate: false, cover: TerminalFrameCover(presentedTop: presentedTop, surfaceRows: surfaceRows),
                                           visibleTop: visible.lowerBound, visibleBottom: visible.upperBound,
                                           documentRows: document.originRow..<document.endRow, elapsed: elapsed) {
            unfreeze()
            return
        }
        if recover {
            sizingLog.notice("held frame kept at the cap: rows \(visible.lowerBound, privacy: .public)..<\(visible.upperBound, privacy: .public) not in the frame at \(self.presentedTop, privacy: .public) (report \(self.scrollbar.offset, privacy: .public), request \(self.viewportTop, privacy: .public))")
            placeFrameAgain(visible: visible)
        }
        // The next present releases it once its frame covers the page; this
        // is the bound.
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0, TerminalHeldFrame.coverCap - elapsed)) { [weak self, weak view] in
            guard let self, let view, self.freezeView === view else { return }
            self.releaseHeldFrameAtCap(held, recover: false)
        }
    }

    /// The longest a held frame stays up after a reset.
    static let freezeCap: TimeInterval = TerminalHeldFrame.cap

    /// Whether the new screen has enough to show (`TerminalHeldFrame`): on the
    /// alternate screen, 30 % of the TUI's rows with text; a shell's replay
    /// once it has any text.
    private func replayHasContent() -> Bool {
        let rows = model.isTUI ? max(1, tuiRows) : max(1, surface.grid.rows)
        guard let text = surface.activeAreaText() else { return true }
        return TerminalHeldFrame().shouldRelease(isAlternate: model.isTUI,
                                                 nonBlankRows: TerminalHeldFrame.nonBlankRows(in: text, limit: rows),
                                                 rows: rows, elapsed: CACurrentMediaTime() - freezeStarted)
    }

    private func unfreeze() {
        #if DEBUG
        heldCommitted = false
        #endif
        // The new grid is presented: the area takes its rows in this pass,
        // with the still's removal (one commit).
        if areaSwapPending { swapArea() }
        #if DEBUG
        if freezeView != nil { probeNote("still released after \(Int((CACurrentMediaTime() - freezeStarted) * 1000)) ms (state=\(scroll.state)); \(probeTopRow)\(probePlaceCheck())") }
        #endif
        if freezeView != nil { probeRebuild("released") }
        freezeView?.removeFromSuperview()
        freezeView = nil
        stillScrolls = false
        freezeBatches = 0
        holdAwaitsReset = false
        heldRows = nil
        olderFrames = .none
    }

    /// The app left (false) or is coming back to (true) the foreground.
    ///
    /// Leo, 2026-11-12: "when i load in it show me uncompact then squish". The
    /// background releases the phone's size at once, so the Mac's grid grows;
    /// the mirror follows it, and coming back would show the Mac's wide grid
    /// until the reclaim's resize reset the mirror at the phone's size. The page as it was when
    /// the app left (the phone's own grid) now stays up until that reset's
    /// replay is drawn: one steady frame at phone width.
    func appActiveChanged(_ active: Bool) {
        guard active else {
            backgroundStill = view.window != nil && !hostLayout.differsFromPhone
                ? view.snapshotView(afterScreenUpdates: false) : nil
            return
        }
        // Back in the foreground: UIKit posted no hide for a keyboard that
        // went while the app was away, so the dock may still hold its inset.
        keyboardTracker.dropKeyboardWithoutOwner()
        let still = backgroundStill
        backgroundStill = nil
        guard let still, freezeView == nil, view.window != nil, hostLayout.differsFromPhone else { return }
        sizingLog.notice("foreground: the Mac's grid is not the phone's; the page from before holds until the reclaim's replay")
        still.frame = view.bounds
        still.isUserInteractionEnabled = false
        view.insertSubview(still, belowSubview: bottomBacking)
        freezeView = still
        freezeBatches = 0
        placedSinceHold = false
        freezeStarted = CACurrentMediaTime()
        holdAwaitsReset = true
        let held = ObjectIdentifier(still)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.freezeCap) { [weak self, weak still] in
            guard let self, let still, self.freezeView === still else { return }
            // No reset came (the Mac kept its grid): the live page shows.
            if self.holdAwaitsReset {
                self.unfreeze()
            } else {
                self.releaseHeldFrameAtCap(held, recover: true)
            }
        }
    }

    /// Shows the bottom fade while rows are scrolled under the composer.
    private func updateBottomFade() {
        // Only when rows are really under the composer (following rests on
        // the bottom, whatever the insets did mid-animation).
        let under = !model.isTUI && !following && scrollView.contentOffset.y < maxOffsetY - 1
        let alpha: CGFloat = under ? 1 : 0
        if bottomFade.alpha != alpha { bottomFade.alpha = alpha }
        // The soft scroll edge blurs what is under the composer. At the
        // bottom the last row rests on the card and nothing is under it: no
        // edge effect over the last row (user report 2026-10-14).
        if #available(iOS 26, *), scrollView.bottomEdgeEffect.isHidden == under {
            scrollView.bottomEdgeEffect.isHidden = !under
        }
    }

    // MARK: Layout

    private func layoutTerminal() {
        let bounds = view.bounds
        guard bounds.width > 0 else { return }
        // After any layout (the page's size, the insets, the composer): the
        // scroll model places the rows (F4, F8: never past the end, the last
        // row on the composer when following, a reader on their rows).
        defer { applyScroll() }
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") {
            NSLog("mobileterm layout kb=%@ stack=%@ view=%@ window=%@", NSCoder.string(for: keyboardDock.guide.layoutFrame), NSCoder.string(for: bottomStack.frame), NSCoder.string(for: view.frame), NSCoder.string(for: view.convert(view.bounds, to: nil)))
        }
        #endif
        let measured = surface.cellSize
        if measured.height > 0 { cell = measured }
        let cellHeight = cell.height > 0 ? cell.height : 16
        // The screen plus a margin above and below the visible rows
        // (TerminalMirrorRows). The rows depend on the screen, not on this
        // layout's height (V2-1: a grid zoom's transient page height resized
        // the mirror mid-stream). Out of a window, the rows stay as they are.
        let screen = view.window?.screen
        let rows = screen == nil && surfaceRows > 0 ? surfaceRows
            : TerminalMirrorRows.rows(pageHeight: bounds.height, screenSize: screen?.bounds.size ?? bounds.size,
                                      cellHeight: cellHeight, scale: screen?.scale ?? surface.renderScale, marginRows: Self.marginRows)
        if rows != surfaceRows {
            sizingLog.notice("mirror rows \(self.surfaceRows, privacy: .public) -> \(rows, privacy: .public) cause=layout page \(Int(bounds.height), privacy: .public)pt")
            surfaceRows = rows
            viewportTop = -1
        }
        let layout = hostLayout
        mirrorWidth = layout.surfaceWidth
        laidOutHostRows = layout.hostRows
        let surfaceSize = CGSize(width: layout.surfaceWidth, height: CGFloat(rows) * cellHeight)
        if surface.bounds.size != surfaceSize {
            UIView.performWithoutAnimation {
                surface.frame.size = surfaceSize
                surface.layoutIfNeeded()
            }
        }

        // Rows: toolbar bottom to the composer stack's resting top. A shell
        // keeps the keyboard-down rows; a full-screen app gets the rows above
        // the stack where the keyboard holds it now, so the soft keyboard is a
        // real (debounced) resize and the app redraws its own screen
        // (`TerminalGridSizing`).
        let stackTop = model.isTUI ? restingStackTop - keyboardRise : restingStackTop
        let newTUIRows = TerminalGridSizing(cellHeight: cellHeight).rows(stackTop: stackTop, chromeTop: chromeTop)
        // The phone claims its own grid; only the rendering follows the Mac's.
        let columns = layout.phoneColumns
        // Only a rows-only change (the soft keyboard, a chrome change: Hide
        // Toolbar, a tab's insets) is held: a new width (a rotation) shows
        // the page's grid, letterboxed or shifted to the cursor as it is,
        // until the Mac redraws.
        if newTUIRows != tuiRows, model.isTUI, tuiRows > 0, columns == gridColumns {
            tuiGridHold.rowsChanged(from: tuiRows, to: newTUIRows, shownRows: appliedHostRows ?? model.session.remoteRows)
            armGridHoldExpiry()
        }
        if newTUIRows != tuiRows || columns != gridColumns {
            // What each size the phone claims was measured from (`pair termlog`).
            sizingLog.notice("page grid \(self.gridColumns, privacy: .public)x\(self.tuiRows, privacy: .public) -> \(columns, privacy: .public)x\(newTUIRows, privacy: .public): page \(Int(bounds.height), privacy: .public) pt, top \(Int(self.chromeTop), privacy: .public), stack top \(Int(stackTop), privacy: .public), bottom inset \(Int(self.embeddedInsets.bottom), privacy: .public), \(self.view.window == nil ? "no window" : "in a window", privacy: .public), \(self.model.pageShown ? "shown" : "not shown", privacy: .public)")
            tuiRows = newTUIRows
            gridColumns = columns
        }
        if rowsAtLastStop == nil, !replayHold.keyboardMoving { rowsAtLastStop = newTUIRows }
        // The area keeps the grid on screen until the Mac's new one is in.
        applyTUIAreaHeight(cellHeight: cellHeight)
        if columns > 0 { measuredGrid(columns: columns, rows: newTUIRows) }
        applyContentWidth()
        applyTUIPlacement()

        // Insets: content starts under the toolbar and ends above the composer.
        let top = chromeTop
        // The last row rests 8 pt above the composer card (SPEC M3).
        var bottom = TerminalDocumentLayout.bottomInset(pageHeight: bounds.height, composerTop: bottomStack.frame.minY)
        // A grid shorter than the page pins to the top: its last row rests
        // above the letterbox, not on the composer.
        let pins = pinsHostGrid
        if pins, let pinned = hostLayout.pinnedBottomInset(pageHeight: bounds.height, top: top) {
            bottom = max(bottom, pinned)
        }
        if pins != documentPinsHostGrid {
            // The pin came or went (the Mac's rows, the keyboard): measure the document again now.
            documentPinsHostGrid = pins
            outputSinceProbe = true
            updateDocument()
        }
        let insets = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
        // The scroll indicator runs from the toolbar's bottom edge to the composer stack's top edge
        // (`ScrollIndicatorEdges`, T28): a pinned grid's letterbox is the content's own. Every pass.
        runScrollIndicator()
        if scrollView.contentInset != insets {
            let previousOffset = scrollView.contentOffset.y
            scrollView.contentInset = insets
            if following || dragPinsToComposer, !model.isTUI {
                // Rides the keyboard: the offset changes inside the keyboard's
                // animation; the surface covers both ends of it.
                updateViewport(visibleMinY: min(previousOffset, maxOffsetY))
                if dragPinsToComposer {
                    settingOffset = true
                    scrollView.contentOffset.y = maxOffsetY
                    settingOffset = false
                } else if !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating, glide == nil, cell.height > 0,
                          let target = scroll.target(layout: document, rowHeight: cell.height, topInset: scrollView.contentInset.top,
                                                     bottomOffsetY: maxOffsetY) {
                    // Following: the offset moves here, in this pass, so it
                    // rides the keyboard's animation. Left to applyScroll, a
                    // stream's newest rows not yet presented made it wait for
                    // a frame (jumpAwaitsFrame) and then move in one step,
                    // outside the animation: the rows jumped up to their end
                    // with the keyboard still rising and the composer caught
                    // up with them (up to 400 pt of background between).
                    // The rows a frame behind are the newest, at the bottom;
                    // the next present brings them.
                    settingOffset = true
                    scrollView.contentOffset.y = target
                    settingOffset = false
                    // Ghostty draws the rows at the new offset too.
                    updateViewport(visibleMinY: target)
                }
            }
        }
        applyHostGridNote()
        #if DEBUG
        probeGrids()
        #endif
    }

    #if DEBUG
    /// `-cmux-edge-probe`: the grids of the page on screen (TerminalNarrowGridUITests): the
    /// mirror's columns (`termMirror`, the size Ghostty was given `termGhostty`, the grid its
    /// terminal parses at `termGrid`), the phone's grid
    /// (`termPhone`), the Mac's grid drawn (`termHost`, and `termDrawn`: each one drawn, with
    /// the attach and every reset), the last size sent (`termSent`), the
    /// mirror's share of the page's width in percent (`termWidthPct`), a held still over the
    /// screen (`termFreeze`), the grid the screen's last frame says it was laid out at
    /// (`termContent`, the mock Mac's "laid out at CxR" line) and the lengths of the rules on
    /// the screen's rows (`termRules`: one, the mirror's width, when the screen is whole), and
    /// the output batches that reached the surface before Ghostty had its size (`termEarly`),
    /// and the words on the cursor's row (`termCursor`).
    /// Read every 0.5 s while the probe is on, so a reading is never older than that.
    func probeGrids() {
        guard EdgeSwipeProbe.enabled else { return }
        if probeTimer == nil {
            probeTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.probeGrids() }
            }
        }
        guard view.window != nil, model.pageShown else { return }
        let rows = surface.debugActiveRows()
        if let row = rows.last(where: { $0.contains("laid out at ") }), let range = row.range(of: "laid out at ") {
            EdgeSwipeProbe.set("termContent", String(row[range.upperBound...].prefix { $0.isNumber || $0 == "x" }))
        }
        // Each row's run of a full-screen app's rule (`─`): one length, the grid's, when the
        // screen was drawn at the mirror's width; two (a rule wrapped) when it was not.
        let rules = Set(rows.map { $0.filter { $0 == "─" }.count }.filter { $0 > 0 }).sorted()
        EdgeSwipeProbe.set("termRules", rules.isEmpty ? "-" : rules.map(String.init).joined(separator: ","))
        EdgeSwipeProbe.set("termFreeze", freezeView == nil ? "0" : "1")
        // The words on the cursor's row, joined by `_` (the probe's line is split at spaces);
        // `-`: a blank row, or the cursor is on no row of the page.
        let cursorWords = surface.cursorViewportRow
            .flatMap { surface.debugReadRow(tag: GHOSTTY_POINT_VIEWPORT, y: $0) }
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: "_") } ?? ""
        EdgeSwipeProbe.set("termCursor", cursorWords.isEmpty ? "-" : cursorWords)
        let layout = hostLayout
        EdgeSwipeProbe.set("termMirror", "\(layout.columns)")
        EdgeSwipeProbe.set("termGhostty", "\(surface.grid.columns)x\(surface.grid.rows)")
        EdgeSwipeProbe.set("termEarly", "\(surface.debugFeedsBeforeSize)")
        EdgeSwipeProbe.set("termGrid", "\(surface.terminalGrid.columns)x\(surface.terminalGrid.rows)")
        EdgeSwipeProbe.set("termPhone", "\(layout.phoneColumns)x\(tuiRows)")
        EdgeSwipeProbe.set("termHost", "\(appliedHostColumns.map(String.init) ?? "-")x\(appliedHostRows.map(String.init) ?? "-")")
        EdgeSwipeProbe.set("termSent", sentGrid.map { "\($0.columns)x\($0.rows)" } ?? "-")
        EdgeSwipeProbe.set("termSends", debugSends.isEmpty ? "-" : debugSends.joined(separator: ","))
        EdgeSwipeProbe.set("termDrawn", debugDrawn.isEmpty ? "-" : debugDrawn.joined(separator: ","))
        let width = view.bounds.width - 2 * Self.sidePadding
        EdgeSwipeProbe.set("termWidthPct", width > 0 ? "\(Int((layout.surfaceWidth / width * 100).rounded()))" : "-")
    }
    #endif

    #if DEBUG
    private var probeTimer: Timer?
    /// The sizes this page sent, newest last (the probe's `termSends`).
    private var debugSends: [String] = []
    /// What this page's screen was given, newest last, each with the milliseconds since the
    /// page was made (the probe's `termDrawn`): `attached` (the session says so), `reset` (a
    /// replay starts) and each grid drawn that is not the one before it.
    private var debugDrawn: [String] = []
    private let debugBorn = CACurrentMediaTime()

    private func debugDrew(_ what: String) {
        guard EdgeSwipeProbe.enabled else { return }
        debugDrawn.append("\(what)@\(Int((CACurrentMediaTime() - debugBorn) * 1000))")
        if debugDrawn.count > 24 { debugDrawn.removeFirst(debugDrawn.count - 24) }
    }
    #endif

    private var maxOffsetY: CGFloat {
        TerminalDocumentLayout.bottomOffset(contentHeight: scrollView.contentSize.height, viewportHeight: scrollView.bounds.height,
                                            topInset: scrollView.contentInset.top, bottomInset: scrollView.contentInset.bottom)
    }

    /// Recomputes the document height from Ghostty's scrollbar and the cursor.
    private func updateDocument() {
        // (`rebuildAwaitsReport`: a replay's rows are laid out where the page is, at its report.)
        guard !model.isTUI, cell.height > 0, !replayGate.isReplaying, !rebuildAwaitsReport else { return }
        // The document only grows with output (the total changes); probing the
        // cursor moves Ghostty's viewport for a moment, so it is not repeated
        // for reports that only moved the viewport (scrolling).
        guard scrollbar.total != documentTotal || document == nil || outputSinceProbe else { return }
        // A finger or a deceleration owns the page: grow the end by the new
        // rows and read nothing under Ghostty's lock (user report
        // 2026-10-14: a drag stuttered while an agent streamed). The page is
        // measured again when the gesture ends (settleScroll).
        if scroll.isInteracting, !Self.legacyInteraction, let current = document, scrollbar.total >= documentTotal, !placesFromReport {
            let next = current.grown(fromTotal: documentTotal, toTotal: scrollbar.total)
            documentTotal = scrollbar.total
            measureAfterGesture = true
            probeCount("document-grow")
            if next != current {
                document = next
                setContentHeight(next.contentHeight(cellHeight: cell.height))
            }
            return
        }
        // The scrollback shrank (`clear`, ESC [3J): the rows the user was
        // reading are gone. Follow the prompt again, like Terminal.
        if scrollbar.total < documentTotal, scrollbar.total <= max(surface.grid.rows, 1) { scroll.reset() }
        let previousTotal = documentTotal
        documentTotal = scrollbar.total
        outputSinceProbe = false
        probeCount("document-measure")
        // The cursor's row: read when it is in the viewport; while the page
        // shows older rows, its last distance from the end (an inline TUI
        // keeps its input box at the same place from the bottom).
        // Against Ghostty's viewport as last reported, or as last asked for
        // when the request is newer: a request inside the active area
        // follows it, so an older request put the cursor rows above where
        // it is drawn (termqa N3).
        var cursor = surface.cursorViewportRow.map {
            viewportTracker.cursorRow(viewportRow: $0, reportedOffset: scrollbar.offset, totalRows: scrollbar.total,
                                      gridRows: surface.grid.rows)
        }
        if let cursor {
            cursorRowsFromEnd = max(0, scrollbar.total - 1 - cursor)
        } else if let distance = cursorRowsFromEnd {
            cursor = max(0, scrollbar.total - 1 - distance)
        }
        // The Mac's screen is the bottom `remoteRows` rows of the mirror.
        let screenTop = max(0, scrollbar.total - (feedHostRows ?? surface.grid.rows))
        // The Mac's cursor is on its screen. In the mirror it can stand above it: a scroll region
        // set from the Mac's first row homes the cursor to the mirror's first row, and a move up
        // stops at the mirror's top, not the Mac's. The document's top never follows it into the
        // rows above the Mac's screen that nothing wrote: they were the empty page a reader could
        // scroll into above the first row (Aziz, 2026-12-15, "a weird large gap at the very top").
        if model.session.remoteRows != nil, let row = cursor, row < screenTop { cursor = screenTop }
        var blank: Int? = document?.originRow
        if model.session.remoteRows == nil {
            // A local session writes from row 0: no mirror rows above it.
            blank = 0
        } else if placesFromReport || originScanDue
                    || TerminalDocumentLayout.needsOriginScan(previous: document, previousTotal: previousTotal,
                                                              totalRows: scrollbar.total, screenRows: surface.grid.rows) {
            originScanDue = false
            // Back from a TUI (until the user scrolls) the primary screen is
            // being redrawn and resized: read the top again on every update,
            // so earlier output is never left above an origin read too early (R2-1).
            let last = min(scrollbar.total - 1, cursor ?? (scrollbar.total - 1))
            blank = measured("document-origin-scan") { rowReader.leadingBlankRows(through: TerminalAbsoluteRow(max(0, last))) } ?? blank
        }
        // Rows an inline TUI draws below the cursor (Codex CLI's hints).
        var lastContent: Int?
        if documentPinsHostGrid {
            // A grid shorter than the page is shown whole, pinned to the top
            // with the letterbox below it: the document holds all its rows,
            // blank ones at its top too, and ends at its last row.
            blank = min(blank ?? screenTop, screenTop)
            lastContent = scrollbar.total - 1
        } else if let cursor, cursor + 1 <= scrollbar.total - 1 {
            lastContent = measured("document-last-row") {
                rowReader.lastNonBlankRow(from: TerminalAbsoluteRow(cursor + 1), through: TerminalAbsoluteRow(scrollbar.total - 1))?.index
            }
        }
        let measured = TerminalDocumentLayout.make(totalRows: scrollbar.total, cursorRow: cursor, leadingBlankRows: blank,
                                                   lastContentRow: lastContent)
        if document == nil { endHold.reset() }
        let next = endHold.hold(measured, totalRows: scrollbar.total, cursorRow: cursor, screenTopRow: screenTop)
        guard next != document else {
            positionHostGridNote()
            return
        }
        let shift = CGFloat(next.originRow - originRow) * cell.height
        let hadDocument = document != nil
        document = next
        setContentHeight(next.contentHeight(cellHeight: cell.height))
        positionHostGridNote()
        if hadDocument, shift != 0 {
            // The top moved (cleared, or found): the frame on screen goes
            // where its rows now belong.
            place(atRow: presentedTop)
            selection.redraw()
            tuiSelection.redraw()
            finder.redraw()
        }
        // The scroll model places the rows: the bottom when following, the
        // anchored rows when reading, nothing while a finger owns the page.
        applyScroll(fromOutput: true)
    }

    /// Input is about to go to the program: on the primary screen, follow
    /// the output again and jump to the prompt if the user scrolled away.
    /// (Output alone never moves someone who scrolled up; typing does.)
    func revealCursorForInput() {
        followCursorColumn()
        guard cell.height > 0, !model.isTUI else { return }
        fling?.stop()
        fling = nil
        stopGlide()
        dropReadersPlace()
        // (What the key prints comes after output held for the reader: that goes at once.)
        if readerHolding { probeCount("reader-hold-typed") }
        if readerHolding || readerDraining { readerDrainEnds = CACurrentMediaTime() }
        scroll.input()
        applyScroll()
    }

    /// Rows kept rendered above and below the visible rows. A frame for a new
    /// viewport takes a few display frames to arrive; a fling at 9000 pt/s
    /// moves about 5 rows per 120 Hz frame, so the previous frame must still
    /// cover the screen for several of them.
    static let marginRows = 48

    /// Leading and trailing padding of the grid inside the page (SPEC M5):
    /// the first and last columns clear the display's corner radius. The
    /// background still fills the page edge to edge.
    static let sidePadding: CGFloat = 6

    /// Asks Ghostty for a viewport that covers the visible rows with margin on
    /// both sides, once the visible rows come within half a margin of the
    /// requested viewport's edges. The surface itself moves only when a frame
    /// for the new viewport is presented (`surfacePresented`).
    ///
    /// Ghostty's viewport follows the output from the last request for the newest rows until one for a
    /// row above them. `staying` (output is about to be fed under a reader who left them): the request
    /// that ends that, whatever the frame's margin.
    private func updateViewport(visibleMinY requested: CGFloat, force: Bool = false, staying: Bool = false) {
        guard !model.isTUI, cell.height > 0, surfaceRows > 0 else { return }
        // (Ghostty is at the rows the page goes to next.)
        if !force, !staying, owesFollowMove, viewportFollows { return }
        // A move waiting for its frame asks only for its target's rows (qa11
        // wt-fling-c/d: a report or an inset change asked again for the
        // reader's rows, and that frame came after the end's).
        // Jump to bottom's glide waiting for its entry's frame asks for the
        // entry's rows the same way (a report in between asked again for the
        // reader's rows, and the entry was never drawn).
        let entry = glide?.pendingEntry
        // A glide to the first row runs on the first rows' frame from its first step to its
        // last. Half a margin from a frame's edge the page asks for the next one as a scroll
        // does; in the fastest part of the glide, one frame in three glides was drawn before
        // it was placed (rows 448 pt from where they belong).
        if !force, let glide, glide.edge == .top, entry == nil, targetCovered(-scrollView.contentInset.top) { return }
        let visibleMinY = TerminalScrollGate.requestOffset(awaiting: followAwaitsPresent || entry != nil, current: requested,
                                                           target: entry ?? (followAwaitsPresent ? pendingTarget : nil))
        let maxTop = max(0, scrollbar.total - surfaceRows)
        let visibleTop = originRow + Int(floor(max(0, visibleMinY) / cell.height))
        let visibleBottom = originRow + Int(ceil((max(0, visibleMinY) + view.bounds.height) / cell.height))
        let margin = (surfaceRows - Int(ceil(view.bounds.height / cell.height))) / 2
        // Ghostty's viewport as last reported; it may follow the output on its
        // own (a request inside the active area keeps it at the bottom).
        let current = scrollbar.total > 0 ? scrollbar.offset : viewportTop
        // A row at the newest ones would have Ghostty follow the output again: not for a reader above them
        // while output comes. (With none, the end's rows are asked for in time for a page on its way there.)
        let lowest = staying || (readerIsAbove && !viewportFollows && CACurrentMediaTime() - fedAt < Self.outputPause) ? maxTop - 1 : maxTop
        let top = min(max(0, visibleTop - margin), lowest)
        // (Near the end a frame has few rows below the page until more output comes. A request takes
        // Ghostty's lock: one for each few rows of it, not for each batch, once the page is covered.)
        let uncovered = visibleBottom > current + surfaceRows
        let needsNew = current < 0 || staying
            || (visibleTop < current + margin / 2 && current > 0)
            || (visibleBottom > current + surfaceRows - margin / 2 && current < lowest
                && (lowest == maxTop || uncovered || top - current >= margin / 6))
            || current > maxTop
        guard needsNew || force else { return }
        guard top != current || force || staying else { return }
        // Ghostty reports a viewport other than the one last asked for (a
        // cursor probe or a reset moved it): ask again rather than wait for a
        // report that will not come, which left the visible rows blank.
        if top != viewportTop {
            recentTops.append(viewportTop)
            if recentTops.count > 6 { recentTops.removeFirst() }
            viewportTop = top
        } else if scrollbar.total == 0 {
            return
        }
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") { NSLog("mobileterm request %d (current %d visibleTop %d)", top, current, visibleTop) }
        #endif
        surface.frameOrder.lastAskEnded(requestFollows ? .withTheOutput : requestMayFollow ? .eitherWay : .atItsRow)
        requestedNewest = top >= maxTop
        viewportTracker.request(top)
        probeCount("viewport-request")
        // A page that follows the end, or glides to it, asks for the end by name. `maxTop` is
        // the page's count of a frame or more ago while output streams, so as a row it was
        // above Ghostty's own active area by then and got pinned: Jump to bottom's glide drew
        // a frame of the end, then one pinned some rows above it, and again, each pinned one
        // moving the surface back up under the page (verify/terminal-scroll-flood.md: one
        // blank frame per Jump to bottom). A reader resting near the end keeps the row: those
        // are the rows they look at, whatever arrived since.
        let wantsEnd = top >= maxTop && maxTop > 0 && (scroll.isFollowing || glide?.edge == .bottom)
        measured("viewport-request") {
            if wantsEnd { surface.scrollToNewestRows() } else { surface.scroll(toRow: top) }
        }
        // (A pinned viewport's rows; a full-screen app has no scrollback to prune.)
        if !wantsEnd, top < maxTop, !model.isTUI { keepPruneWitnesses(top: top) }
    }

    /// Ghostty's viewport is at the newest rows, or was sent there: it moves down with the output. (A
    /// terminal nothing was asked of yet is there too.)
    private var viewportFollows: Bool {
        requestedNewest || surface.newestRowsRequested || viewportTop < 0
            || (viewportTracker.reportedSinceRequest && scrollbar.offset >= scrollbar.total - surfaceRows)
    }

    /// Jump to bottom's glide is on its way to the newest rows, or a finger (or a bounce) has the page at
    /// them: rows that come now move the end and not the page. (A finger just down is not a drag yet, and
    /// the page still follows by its state.)
    private var staysBehindOutput: Bool {
        guard !model.isTUI, cell.height > 0, !replayGate.isReplaying, !dragPinsToComposer else { return false }
        return glide?.edge == .bottom || (viewportFollows && !readerIsAbove && (!scroll.isFollowing || gestureOwnsPage))
    }

    /// When output was last fed, and how long after it more is not expected.
    private var fedAt: CFTimeInterval = 0
    private static let outputPause: CFTimeInterval = 0.25
    /// How far above the end a page has left it: from less, a scroll down is at the last row before a
    /// viewport asked for then is drawn.
    private static let leftEndRows: CGFloat = 4

    /// When output was last fed to a page that followed it, and the longest its frame is waited for.
    private var followedFeedAt: CFTimeInterval = 0
    private static let followedFeedTime: CFTimeInterval = 0.1

    /// A finger is down, no drag yet, and rows fed before it came are not on screen: the page still goes to
    /// them with their frame, as it would have a moment before. (Left where the finger found it, it showed
    /// the newest rows in the place of its own until their request was drawn, or until the drag began.)
    private var owesFollowMove: Bool {
        scroll.isFollowing && scrollView.isTracking && !scrollView.isDragging && !scrollView.isDecelerating
            && (followAwaitsPresent || CACurrentMediaTime() - followedFeedAt < Self.followedFeedTime)
    }

    /// A person holds the page, or left it to read, some rows above the newest ones.
    private var readerIsAbove: Bool {
        (!scroll.isFollowing || gestureOwnsPage) && !followAwaitsPresent && glide == nil && !dragPinsToComposer
            && !model.isTUI && cell.height > 0 && scrollbar.total > surfaceRows
            && scrollView.contentOffset.y <= maxOffsetY - Self.leftEndRows * cell.height
    }

    /// Output is about to be fed: Ghostty's viewport stays where the reader is. (It followed the output
    /// until the page came within half a margin of the frame's first row. A burst of more rows than that
    /// came first: the next frame was the newest rows', in the place of the ones a finger had just
    /// scrolled to, until the request it led to was drawn.)
    private func viewportStaysWithReader() {
        guard viewportFollows, readerIsAbove, !replayGate.isReplaying, rebuild == nil, freezeView == nil else { return }
        probeCount("viewport-stays")
        updateViewport(visibleMinY: scrollView.contentOffset.y, staying: true)
    }

    /// The viewport at the newest rows, as in the last report that had it there.
    private var newestTop: Int?
    /// The viewport the frame on screen was drawn for, by the order of the draws: the last one asked
    /// for before it, or the newest rows. Nil: not known. (Under a still: `placeUnderStill`.)
    private var drawnTop: Int? {
        guard freezeView == nil, !replayGate.isReplaying, let drawn = surface.frameOrder.viewports, drawn.possible.isEmpty else { return nil }
        switch drawn.known {
        case TerminalFrameOrder.eitherWay: return nil
        case let row? where row != TerminalFrameOrder.newestRows && !(row == viewportTop && requestFollows):
            return row == viewportTop && requestMayFollow ? nil : row
        default: return newestTop
        }
    }
    /// The last request was for a row among the newest ones, by the row count of then.
    private var requestedNewest = false
    /// The last request was for a row among the newest ones (a page dragged down to its end), which
    /// Ghostty follows from then on: its frames are at the newest rows, not at that one. (Not a row far from
    /// them: a report from before the request can still say the viewport is at the end.)
    private var requestFollows: Bool {
        requestedNewest && !surface.newestRowsRequested && viewportTracker.reportedSinceRequest && scrollbar.offset == scrollbar.total - max(1, surfaceRows)
    }
    /// It was not heard yet whether Ghostty follows from that row or stays at it.
    private var requestMayFollow: Bool {
        requestedNewest && !surface.newestRowsRequested && !viewportTracker.reportedSinceRequest
    }

    /// A frame was presented: put the surface where its rows belong, in the
    /// same transaction. Ghostty renders on its own thread and its viewport
    /// reports (scrollbar) and frames reach the main thread in either order,
    /// and a frame rendered before a request can arrive after it. So the
    /// frame's viewport is read from its pixels: its cell rows are matched
    /// against the previous frame's rows for the candidate shifts (none, the
    /// last report, the last request), and the best match places it.
    // perf-hot: 3ms ios-terminal-scroll (every presented frame: one per display frame while output streams)
    private func surfacePresented() {
        latencyMeter.framePresented()
        // The card's text held over the page goes with the first frame of the Mac's rows.
        model.framePresented()
        #if DEBUG
        if TerminalLatencyTrace.shared.isTraced(model.session) { TerminalLatencyTrace.hit(.present) }
        #endif
        if firstEcho.presented() { LaunchMarks.shared.mark("terminal_echo_presented") }
        if model.connectionState.isAttached { LaunchMarks.shared.mark("terminal_ready") }
        #if DEBUG
        if let probe = TerminalBenchProbe.shared, probe.counts(self) {
            probe.presented()
            if probe.readScreen == nil {
                probe.readScreen = { [weak self] in self?.surface.screenRows()?.rows }
            }
        }
        devProbe?.presented()
        #endif
        #if DEBUG
        // What Ghostty just presented against what covers it: a grid of other
        // rows than the area's with no committed still over it is a torn frame.
        if model.isTUI, let fed = feedHostRows, fed != tuiGridHold.rows(page: tuiRows), !(freezeView != nil && heldCommitted) {
            flickerTrace?.countTorn(fed: fed, area: tuiGridHold.rows(page: tuiRows))
        }
        #endif
        // A TUI's screen has no scroll: the held frame goes once the replay drew.
        if model.isTUI, freezeView != nil, heldFrameMayGo() { unfreeze() }
        guard !model.isTUI, cell.height > 0 else { return }
        let scale = view.window?.screen.scale ?? surface.renderScale
        let rowPixels = Int((cell.height * scale).rounded())
        var top = scrollbar.offset
        #if DEBUG
        presentDebug = ""
        #endif
        let match = TerminalPresentMatch(presentedTop: presentedTop, reportedTop: scrollbar.offset, requestedTop: viewportTop,
                                         recentRequests: recentTops, activeTop: max(0, scrollbar.total - surfaceRows),
                                         requestIsNewer: viewportTop >= 0 && !viewportTracker.reportedSinceRequest,
                                         drawnTop: drawnTop)
        let epoch = surface.viewportEpoch
        if !placesFromReport, let known = match.knownTop(steady: steadyViewport, epoch: epoch) {
            // Reading scrollback while output streams: the viewport has not
            // moved since a read frame confirmed it, so no pixel read.
            top = known
            presentSkips += 1
            probeCount("present-known")
            #if DEBUG
            presentDebug = " steady"
            #endif
        } else if let rows = measured("present-read", { surface.presentedRowSignatures(rowHeight: rowPixels, band: presentReadBand) }) {
            steadyViewport = nil
            if let previous = presentedRows {
                let result = match.match(previous: previous, current: rows)
                top = result.top
                #if DEBUG
                if TerminalScrollProbe.shared != nil { presentDebug = result.matched ? "m" : "u" }
                #endif
                #if DEBUG
                if !result.matched, top != presentedTop, TerminalFrameLog.isEnabled {
                    sizingLog.notice("present: no match, placed at \(top, privacy: .public) (was \(self.presentedTop, privacy: .public), report \(self.scrollbar.offset, privacy: .public), request \(self.viewportTop, privacy: .public)\(match.requestIsNewer ? ", newer" : "", privacy: .public))")
                }
                #endif
                steadyViewport = placesFromReport ? nil : match.confirmed(result, epoch: epoch)
                #if DEBUG
                if CommandLine.arguments.contains("-CmuxMobilePresentLog") {
                    presentDebug = match.candidateShifts.map { String(format: " %d:%.2f", $0, TerminalPresentMatch.score(previous, rows, shift: $0)) }.joined()
                }
                #endif
            }
            presentedRows = rows
            #if DEBUG
            probeFrame = (surface.presents, rows)
            #endif
            presentReads += 1
            probeCount("present-read")
        }
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobilePresentLog") {
            presentLog.append(String(format: "%.4f wall=%.4f top=%d prev=%d sb=%d req=%d off=%.1f", CACurrentMediaTime(), Date().timeIntervalSince1970, top, presentedTop, scrollbar.offset, viewportTop, scrollView.contentOffset.y) + " " + presentDebug)
        }
        #endif
        #if DEBUG
        if TerminalScrollProbe.shared != nil, placeDebug.count < 200 { placeDebug += " \(presentedTop)>\(placesFromReport ? scrollbar.offset : top)\(presentDebug.isEmpty ? "" : "(\(presentDebug))")" }
        #endif
        // Under a still a frame goes to the rows it was drawn for. One drawn before those were asked
        // for stays where it was, and the still over it.
        var older = false
        if !placesFromReport, freezeView != nil {
            if let own = placeUnderStill(reported: top, rows: presentedRows) {
                top = own
            } else {
                older = true
                top = presentedTop
                presentedRows = nil
                steadyViewport = nil
            }
        }
        place(atRow: placesFromReport ? scrollbar.offset : top)
        // Jump to bottom from far up waits for this frame: the page moves to it in the same
        // transaction (moved on the next display tick, the reader's rows were blank for a frame).
        glide?.framePlaced()
        if followAwaitsPresent || owesFollowMove { applyScroll() }
        // A reader's rows are placed first (V2-3), and the held frame goes
        // only once the frame just placed covers the rows the page shows
        // (qa11 wt-read2-a: a frame of the end released it over the
        // reader's rows, one black frame).
        if freezeView != nil, !older {
            placedSinceHold = true
            if heldFrameMayGo() { unfreeze() }
        }
        // (This frame can be the one that says the reader left the oldest rows.)
        readerHoldMayEnd()
    }

    /// The rows the held still shows: a reader's, which the first frame after the still has to show.
    private struct HeldRows {
        var rows: TerminalHeldRows
        /// The row at the top of the page, in the same numbering.
        var readerRow: Int
        let columns: Int
        /// When the rows got their numbers in the rebuilt mirror (nil: not yet).
        var placedAt: CFTimeInterval?

        mutating func shift(by count: Int) {
            rows.top += count
            readerRow += count
        }
    }
    private var heldRows: HeldRows?

    /// A rebuild put the reader's rows `shift` further down.
    private func heldRowsMoved(by shift: Int) {
        guard freezeView != nil, heldRows != nil, heldRows?.placedAt == nil else { return }
        // (Another width wraps them into other rows.)
        guard heldRows?.columns == surface.grid.columns else {
            heldRows = nil
            return
        }
        heldRows?.shift(by: shift)
        heldRows?.placedAt = CACurrentMediaTime()
        #if DEBUG
        probeHeldRows = heldRows.map { ($0.rows, CACurrentMediaTime() + 1) }
        #endif
    }

    /// A rebuild's rows have their numbers: what was asked for before names other rows, and the
    /// viewport of the page is asked for next.
    private func rowsPlaced() {
        surface.frameOrder.forgetAsks()
        olderFrames = .none
        #if DEBUG
        // (The rows an earlier rebuild's still showed have other numbers from here on.)
        if heldRows == nil { probeHeldRows = nil }
        benchReportsFirst()
        #endif
    }

    /// Frames from before the still's rows were asked for: none so far, one since `since`, or waited for long enough.
    private enum OlderFrames: Equatable { case none, since(CFTimeInterval), waited }
    private var olderFrames = OlderFrames.none
    /// How long a still waits for the next frame after one of those, seconds.
    private static let olderFrameWait: CFTimeInterval = 0.15

    /// Where the frame just presented goes under a still; nil: it was drawn before the page's rows
    /// were asked for, and the still waits for the next one. Ghostty reports a viewport as it draws
    /// it, so a frame drawn before the move to the reader's rows, still in the GPU then, is presented
    /// behind the report of that move and was taken for theirs: a reader 12,500 rows up saw the
    /// newest rows for a frame, and their Jump to bottom went with it. Told by the order of the draws,
    /// not by the report (`TerminalFrameOrder`): a page in motion asks for a viewport every few
    /// frames, and each frame is of its own. The first frame drawn after a request can be of the
    /// viewport before it too, and is told by the still's rows.
    private func placeUnderStill(reported top: Int, rows: [UInt64]?) -> Int? {
        guard olderFrames != .waited, let viewports = surface.frameOrder.viewports else { return top }
        var own = viewports.known
        if !viewports.possible.isEmpty {
            let held = heldRows?.placedAt == nil ? nil : heldRows?.rows
            let candidates = (own.map { [$0] } ?? []) + viewports.possible
            // Nothing to tell them by: of two requests for the page's rows the later one, all but
            // always; for the first one the frame can be of any rows, and the next is a draw away.
            own = candidates.first { row in rows.flatMap { held?.shown(by: $0, top: row) } == true }
                ?? (own == nil ? nil : viewports.possible.last)
        }
        // At the newest rows the viewport moves on by itself, and the report has its row, unless the
        // report is of a request made since.
        if let row = own, row >= scrollbar.total - surfaceRows || (row == viewportTop && requestFollows) { own = row != top && surface.frameOrder.wasAsked(for: top) ? nil : top }
        if let own {
            olderFrames = .none
            return own
        }
        probeCount("held-frame-older")
        if olderFrames == .none {
            let now = CACurrentMediaTime()
            olderFrames = .since(now)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.olderFrameWait) { [weak self] in
                guard let self, self.olderFrames == .since(now) else { return }
                self.olderFramesWaited()
            }
        }
        surface.setNeedsTerminalDraw()
        return nil
    }

    /// No frame of the still's rows in time (Ghostty had nothing new to draw): the still goes by the report.
    private func olderFramesWaited() {
        olderFrames = .waited
        guard freezeView != nil, !model.isTUI, cell.height > 0 else { return }
        probeCount("held-frame-unproven")
        placeFrameAgain(visible: visibleRowRange)
        placedSinceHold = true
        if heldFrameMayGo() { unfreeze() }
    }

    #if DEBUG
    /// The still's rows for a second after they were placed: the probe holds the frames that follow against them.
    private var probeHeldRows: (rows: TerminalHeldRows, until: CFTimeInterval)?
    /// The bench's (`TerminalScrollProbe.reportsFirst`): reports wait while a request is late.
    private var benchReportsWait = false

    /// The bench's: after a rebuild the viewport asked for is reported at once and reaches Ghostty
    /// 50 ms later. The frames drawn meanwhile are of the viewport before it, presented behind its
    /// report, as a frame still in the GPU when the report is sent is (seen once in a few hundred rebuilds).
    private func benchReportsFirst() {
        guard TerminalScrollProbe.shared?.reportsFirst == true else { return }
        benchReportsWait = true
        probeCount("bench-report-first")
        surface.scrollsAreLate { [weak self] row in
            guard let self else { return }
            self.scrollbar.offset = row
            self.viewportTracker.report()
        } then: { [weak self] in self?.benchReportsWait = false }
    }
    #endif

    /// A frame was placed since the frame was held (`presentedTop` is in
    /// the replay's numbering).
    private var placedSinceHold = false

    /// The held frame may go (`TerminalHeldFrame.releasesOnPresent`).
    private func heldFrameMayGo() -> Bool {
        guard !holdAwaitsReset else { return false }
        // A newer resize's answer is coming: this replay is not shown.
        guard !newestAnswerAwaited else { return false }
        guard model.isTUI || (placedSinceHold && document != nil && cell.height > 0) else { return false }
        let visible = model.isTUI ? 0..<0 : visibleRowRange
        return TerminalHeldFrame.releasesOnPresent(isAlternate: model.isTUI, replayDrawn: freezeBatches > 0, markPending: restorePending,
                                                   cover: TerminalFrameCover(presentedTop: presentedTop, surfaceRows: surfaceRows),
                                                   visibleTop: visible.lowerBound, visibleBottom: visible.upperBound,
                                                   documentRows: (document?.originRow ?? 0)..<(document?.endRow ?? 0))
    }


    /// While following, a present reads only the rows on screen and 16 rows
    /// on each side (round 7: the full 151-row read cost p99 3.36 ms a
    /// frame). Every other phase reads the whole frame. `-CmuxMobileFullPresentRead`
    /// for A/B.
    private var presentReadBand: Range<Int>? {
        guard following, !scroll.isInteracting, cell.height > 0, surfaceRows > 0,
              !Self.fullPresentRead else { return nil }
        let visibleTop = scrollView.contentOffset.y - surface.frame.minY
        let first = Int(floor(visibleTop / cell.height))
        let last = Int(ceil((visibleTop + scrollView.bounds.height) / cell.height))
        return TerminalPresentMatch.readBand(visible: first..<max(first, last), rowCount: surfaceRows, margin: 16)
    }
    private static let fullPresentRead = CommandLine.arguments.contains("-CmuxMobileFullPresentRead")

    /// Following output waits for the frame that shows it; if none comes
    /// within two display frames (nothing visible changed), it moves anyway.
    private var followAwaitsPresent = false
    private var followFallback: CADisplayLink?
    private var followFallbackTicks = 0
    private var followFallbackLimit = 2
    /// The fallback moves the page even if no frame covers it yet.
    private var forceScroll = false

    /// When the current wait for a frame began (`TerminalScrollGate.maxWait`).
    private var awaitStarted: CFTimeInterval?

    /// The page keeps its frame and waits for Ghostty's next one.
    private func awaitFrame(ticks: Int) {
        if !followAwaitsPresent || awaitStarted == nil { awaitStarted = CACurrentMediaTime() }
        followAwaitsPresent = true
        armFollowFallback(ticks: ticks)
    }

    /// The scroll model's target `target` (content y) shows only rows the
    /// frame on screen covers (`TerminalScrollGate`).
    private func targetCovered(_ target: CGFloat) -> Bool {
        guard let document, surfaceRows > 0, cell.height > 0 else { return true }
        let top = originRow + Int(floor(max(0, target) / cell.height))
        let bottom = originRow + Int(ceil((max(0, target) + view.bounds.height) / cell.height))
        return TerminalScrollGate.movesNow(cover: TerminalFrameCover(presentedTop: presentedTop, surfaceRows: surfaceRows),
                                           visibleTop: top, visibleBottom: bottom, documentRows: document.originRow..<document.endRow)
    }

    /// An offscreen page waits for no frame: the next output or appearance
    /// asks again (round 11 A3: the wait never ended for a page that left).
    private func stopFollowFallback() {
        followFallback?.invalidate()
        followFallback = nil
        followAwaitsPresent = false
        awaitStarted = nil
    }

    private func armFollowFallback(ticks: Int = 2) {
        followFallbackLimit = max(ticks, followFallback == nil ? 0 : followFallbackLimit)
        guard followFallback == nil else { return }
        followFallbackTicks = 0
        let link = CADisplayLink(target: DisplayLinkProxy(owner: self) { [weak self] in
            guard let self else { return }
            guard self.view.window != nil else { return self.stopFollowFallback() }
            self.followFallbackTicks += 1
            guard self.followFallbackTicks >= self.followFallbackLimit || !self.followAwaitsPresent else { return }
            let waited = CACurrentMediaTime() - (self.awaitStarted ?? CACurrentMediaTime())
            if self.followAwaitsPresent, let target = self.pendingTarget,
               !TerminalScrollGate.fallbackMoves(covered: self.targetCovered(target), waited: waited) {
                // The frame for the target is not in yet (fast output, a
                // busy renderer): the page keeps the frame it has rather
                // than move to rows it does not cover (V8 claim 1a, qa11
                // wt-fling-c/d: never, however long). Past the maximum wait
                // it goes as far as the frame's rows reach. Ask again for the
                // viewport and a frame, and check next frame.
                if waited >= TerminalScrollGate.maxWait, let document = self.document {
                    let y = TerminalScrollGate.fallbackOffset(frame: self.surface.frame.minY..<self.surface.frame.maxY,
                                                              target: target, viewport: self.legibleHeight)
                    if abs(y - self.scrollView.contentOffset.y) > 0.5, y >= -self.scrollView.contentInset.top,
                       y <= document.contentHeight(cellHeight: self.cell.height) {
                        self.settingOffset = true
                        self.scrollView.contentOffset.y = y
                        self.settingOffset = false
                        self.updateBottomFade()
                    }
                }
                if self.followFallbackTicks % 6 == 0 {
                    self.updateViewport(visibleMinY: target, force: true)
                    self.surface.setNeedsTerminalDraw()
                }
                return
            }
            self.followFallback?.invalidate()
            self.followFallback = nil
            if self.followAwaitsPresent {
                self.forceScroll = true
                self.applyScroll()
                self.forceScroll = false
            }
        }, selector: #selector(DisplayLinkProxy.step(_:)))
        link.preferredFrameRateRange = .terminal
        link.add(to: .main, forMode: .common)
        followFallback = link
    }

    /// The scroll model's target now, when the page is not moved by UIKit.
    private var pendingTarget: CGFloat? {
        guard !model.isTUI, cell.height > 0 else { return nil }
        return scroll.target(layout: document, rowHeight: cell.height, topInset: scrollView.contentInset.top, bottomOffsetY: maxOffsetY)
    }

    // MARK: Blank page watch (V6-2, V6-3, V6-4)

    private var blankWatch = TerminalBlankWatch()
    private var blankToken: FrameClock.Token?

    /// A finger was down on a page that follows, and no drag, on the last display frame.
    private var fingerRested = false

    private func startBlankWatch() {
        guard blankToken == nil else { return }
        blankToken = FrameClock.shared.subscribe { [weak self] tick in self?.checkBlankPage(now: tick.timestamp) }
    }

    private func stopBlankWatch() {
        if let blankToken { FrameClock.shared.unsubscribe(blankToken) }
        blankToken = nil
        blankWatch = TerminalBlankWatch()
    }

    /// The visible rows (absolute) for the page's offset.
    private var visibleRowRange: Range<Int> {
        let minY = max(0, scrollView.contentOffset.y)
        let top = originRow + Int(floor(minY / cell.height))
        let bottom = originRow + Int(ceil((minY + scrollView.bounds.height) / cell.height))
        return top..<max(top, bottom)
    }

    /// Every display frame: does the frame on screen cover the rows the page
    /// shows? A held frame (`freezeView`) covers the page by itself.
    private func checkBlankPage(now: CFTimeInterval) {
        // A finger rested on a page that follows, and lifted with no drag: no gesture ended, and rows that
        // came meanwhile are below the page.
        let fingerRests = scroll.isFollowing && scrollView.isTracking && !scrollView.isDragging
        if fingerRested, !fingerRests, scroll.isFollowing, !gestureOwnsPage { applyScroll() }
        fingerRested = fingerRests
        guard !model.isTUI, cell.height > 0, surfaceRows > 0, let document, surface.surface != nil,
              view.window != nil, freezeView == nil else {
            _ = blankWatch.observe(covered: true, now: now)
            return
        }
        let visible = visibleRowRange
        let covered = TerminalBlankWatch.covers(presentedTop: presentedTop, surfaceRows: surfaceRows, visibleTop: visible.lowerBound,
                                                visibleBottom: visible.upperBound, documentRows: document.originRow..<document.endRow)
        guard blankWatch.observe(covered: covered, now: now) else { return }
        recoverBlankPage(visible: visible)
    }

    /// The frame log's `blank`: the legible band (below the top inset,
    /// above the composer) shows at least a row's height of background where
    /// the document has rows (`TerminalBlankWatch.showsBlank`). A held frame
    /// covers the page by itself.
    private var legibleRowsBlank: Bool {
        guard !model.isTUI, cell.height > 0, document != nil, surface.surface != nil, view.window != nil, freezeView == nil else { return false }
        let offset = scrollView.contentOffset.y
        let legibleTop = offset + scrollView.contentInset.top
        let legibleBottom = offset + min(scrollView.bounds.height, bottomStack.frame.minY)
        guard legibleBottom > legibleTop else { return false }
        return TerminalBlankWatch.showsBlank(frame: surface.frame.minY..<surface.frame.maxY,
                                             document: 0..<scrollView.contentSize.height,
                                             legible: legibleTop..<legibleBottom, cellHeight: cell.height)
    }

    /// The page has shown uncovered rows past the deadline: nothing it waits
    /// for is coming (a frame placed in a stale numbering, a request whose
    /// frame never arrived). Place the frame by Ghostty's report when that
    /// covers the rows, forget the frame used for matching (the next one is
    /// placed by the report), and ask Ghostty for a viewport and a frame.
    private func recoverBlankPage(visible: Range<Int>) {
        let reportCovers = TerminalBlankWatch.covers(presentedTop: scrollbar.offset, surfaceRows: surfaceRows, visibleTop: visible.lowerBound,
                                                     visibleBottom: visible.upperBound, documentRows: originRow..<(document?.endRow ?? Int.max))
        sizingLog.notice("blank page: rows \(visible.lowerBound, privacy: .public)..<\(visible.upperBound, privacy: .public) not in the frame at \(self.presentedTop, privacy: .public) (report \(self.scrollbar.offset, privacy: .public), request \(self.viewportTop, privacy: .public)) for \(Int((self.blankWatch.uncoveredSince.map { CACurrentMediaTime() - $0 } ?? 0) * 1000), privacy: .public) ms: \(reportCovers ? "placed by the report" : "asked again", privacy: .public) (event \(self.blankWatch.events, privacy: .public))")
        placeFrameAgain(visible: visible)
    }

    /// Places the frame by Ghostty's report when that covers `visible`, forgets
    /// the frame used for matching, and asks Ghostty for a viewport and a frame.
    private func placeFrameAgain(visible: Range<Int>) {
        let reportCovers = TerminalBlankWatch.covers(presentedTop: scrollbar.offset, surfaceRows: surfaceRows, visibleTop: visible.lowerBound,
                                                     visibleBottom: visible.upperBound, documentRows: originRow..<(document?.endRow ?? Int.max))
        steadyViewport = nil
        presentedRows = nil
        if reportCovers {
            place(atRow: scrollbar.offset)
        } else {
            updateViewport(visibleMinY: scrollView.contentOffset.y, force: true)
        }
        if followAwaitsPresent {
            forceScroll = true
            applyScroll()
            forceScroll = false
        }
        surface.setNeedsTerminalDraw()
    }

    private func place(atRow top: Int) {
        presentedTop = top
        let origin = CGPoint(x: Self.sidePadding, y: surfaceTop())
        if surface.frame.origin != origin {
            UIView.performWithoutAnimation { surface.frame.origin = origin }
            if finder.isActive { finder.redraw() }
        }
    }

    /// UIKit moved the page past the rows the frame on screen holds, and no frame that covers
    /// the page has been placed since.
    private var pageOutranFrame = false

    /// How far a bounce past the oldest row is drawn.
    private let topBounce = TerminalTopBounce()
    /// How far up the scroll view's content is drawn from where UIKit has it (`topBounce`).
    private var topBounceLift: CGFloat = 0

    /// A bounce past the oldest row is drawn no further than `TerminalTopBounce` lets it: everything in
    /// the scroll view moves up by the rest. UIKit keeps the offset and its bounce.
    private func applyTopBounce() {
        let overshoot = -(scrollView.contentOffset.y + scrollView.contentInset.top)
        let lift = model.isTUI ? 0 : topBounce.lift(overshoot, band: topBounceBand)
        // (The way back to none is never skipped: a rest is drawn where UIKit has the page.)
        guard lift != topBounceLift, abs(lift - topBounceLift) > 0.01 || lift == 0 else { return }
        topBounceLift = lift
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        scrollView.layer.sublayerTransform = lift > 0 ? CATransform3DMakeTranslation(0, -lift, 0) : CATransform3DIdentity
        CATransaction.commit()
        // The scroll indicator is in the scroll view and stays between the bar and the composer.
        runScrollIndicator()
        // The grid's note is not in the scroll view: it goes where the rows are drawn.
        positionHostGridNote()
    }

    /// The scroll indicator runs from the toolbar's bottom edge to the composer stack's top edge as
    /// drawn. A bounce draws everything in the scroll view higher than UIKit has it
    /// (`applyTopBounce`), the indicator too: its track is set lower by as much, or the thumb rode
    /// up over the bar for as long as the bounce lasted.
    private func runScrollIndicator() {
        scrollView.runVerticalIndicator(chromeBottom: chromeTop + topBounceLift, composerTop: bottomStack.frame.minY + topBounceLift)
    }

    /// The band a person reads, for `TerminalTopBounce`: from under the bar to the dock.
    private var topBounceBand: CGFloat {
        min(scrollView.bounds.height, bottomStack.frame.minY) - scrollView.contentInset.top
    }

    /// The offset for a document whose rows moved down by `moved` under a page at `offset`, every
    /// row drawn where it was. With the page bounced past the oldest row and drawn short of UIKit's
    /// offset (`applyTopBounce`), the rows that came are counted from where the page was drawn: the
    /// offset alone would let go of the lift in one frame, and every row would drop by it.
    private func offsetKeepingTopBounce(from offset: CGFloat, moved: CGFloat) -> CGFloat {
        let top = scrollView.contentInset.top
        let overshoot = -(offset + top)
        guard topBounceLift > 0, overshoot > 0 else { return offset + moved }
        let shown = topBounce.shown(overshoot, band: topBounceBand) - moved
        return -top - topBounce.overshoot(shown: shown, band: topBounceBand)
    }

    /// A point of the scroll view (a touch) as the point of its content drawn there.
    private func drawnPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x, y: point.y + topBounceLift)
    }

    /// The rows a frame holds beyond the page, on each side.
    private var frameSpareRows: Int {
        cell.height > 0 ? max(0, (surfaceRows - Int(ceil(view.bounds.height / cell.height))) / 2) : 0
    }

    /// Where the frame on screen stands (content y): where its rows belong. Except while a
    /// finger or a deceleration has moved the page past them: the scroll indicator dragged moves
    /// it a hundred rows or more per display frame, the frame for a viewport comes a display
    /// frame after it is asked for, and UIKit owns the offset, so the page showed its background
    /// (four empty frames, then eight with a few rows at the top: Aziz, 2026-12-15). The frame
    /// goes with the page then (`TerminalScrollGate.coveringTop`), as a move of the screen's own
    /// keeps the last good frame (`applyScroll`), until one that covers the page is placed.
    private func surfaceTop() -> CGFloat {
        let top = CGFloat(presentedTop - originRow) * cell.height
        guard gestureOwnsPage || pageOutranFrame, !model.isTUI, cell.height > 0, document != nil else {
            pageOutranFrame = false
            return top
        }
        let offset = scrollView.contentOffset.y
        let legibleTop = offset + scrollView.contentInset.top
        let legibleBottom = offset + min(scrollView.bounds.height, bottomStack.frame.minY)
        let frame = top..<(top + surface.frame.height)
        var rows = 0..<max(0, scrollView.contentSize.height)
        // Not over rows no frame has drawn: at the newest rows of a page that follows, UIKit's
        // rubber band has the page past the last row drawn, and rows parsed since (fewer than a
        // frame holds beyond the page) are in the document a display frame before their frame.
        // The frame moved down over them took every row on screen down by them for that frame.
        if scroll.isFollowing, frame.upperBound > max(0, legibleTop), frame.upperBound < rows.upperBound,
           rows.upperBound - frame.upperBound <= CGFloat(frameSpareRows) * cell.height {
            rows = 0..<frame.upperBound
        }
        // By the measure the page is judged blank by (`legibleRowsBlank`): a row's height of background where a person reads.
        guard legibleBottom > legibleTop,
              TerminalBlankWatch.showsBlank(frame: frame, document: rows, legible: legibleTop..<legibleBottom, cellHeight: cell.height) else {
            pageOutranFrame = false
            return top
        }
        pageOutranFrame = true
        return TerminalScrollGate.coveringTop(frame: frame, document: rows, page: offset..<(offset + scrollView.bounds.height))
    }

    /// The still of the rows being rebuilt under a gesture goes with the page the same way
    /// (`stillTop` is where its rows belong): a fling can leave its rows before the replay is drawn.
    private func coverStill() {
        guard stillScrolls, let still = freezeView else { return }
        let offset = scrollView.contentOffset.y
        let y = TerminalScrollGate.coveringTop(frame: stillTop..<(stillTop + still.frame.height), document: 0..<max(0, scrollView.contentSize.height),
                                               page: offset..<(offset + scrollView.bounds.height))
        if still.frame.origin.y != y { UIView.performWithoutAnimation { still.frame.origin.y = y } }
    }


    private func applyMode(tui: Bool) {
        presentedRows = nil
        steadyViewport = nil
        // Moving the surface to another superview resigns first responder:
        // typing into vim, then `:q`, used to drop the keyboard's input on the
        // floor (the composer still said "Typing into terminal").
        let hadFocus = surface.isFirstResponder
        defer {
            if hadFocus, !surface.isFirstResponder { surface.becomeFirstResponder() }
        }
        if tui {
            stopGlide(thenFollow: true)
            copyMode.exit()
            selection.clear()
            scrollView.isScrollEnabled = false
            // A full-screen app owns its screen: under the top bar only the terminal's background,
            // no edge effect over it (Aziz, 2026-12-03).
            if #available(iOS 26, *) { scrollView.topEdgeEffect.isHidden = true }
            placesFromReport = false
            tuiClip.isHidden = false
            tuiHost.addSubview(surface)
            surface.frame = CGRect(x: 0, y: 0, width: hostLayout.surfaceWidth, height: CGFloat(surfaceRows) * cell.height)
            tuiPanX = 0
            tuiRowShift = 0
            applyTUIPlacement()
            viewportTracker.request(0)
            surface.scroll(toRow: 0)
            scrollButtonVisibility = JumpToBottomVisibility()
            setScrollButton(visible: false)
        } else {
            // The app's screen is gone: its selection and fling go with it.
            tuiSelection.clear()
            tuiScroll.stopMomentum()
            endGridHold(layout: false)
            apply(replayHold.cancel(), pageWide: true)
            scrollView.isScrollEnabled = true
            if #available(iOS 26, *) { scrollView.topEdgeEffect.isHidden = false }
            tuiClip.isHidden = true
            scrollView.addSubview(surface)
            viewportTop = -1
            scroll.reset()
            placesFromReport = true
            refreshAfterTUI = true
            // Direct typing outlives the TUI only while the terminal keeps focus.
            if !hadFocus { model.directTyping = false }
            document = nil
            updateDocument()
            applyScroll()
        }
        surface.drawNow()
        finder.rowsReplaced()
        // The note follows the screen it is over (letterbox or corner).
        applyHostGridNote()
        view.setNeedsLayout()
    }

    // MARK: Scrolling

    /// The document's height changed under the page (output, a prune, a
    /// clear). While a shorter height clamps the offset, the scroll that
    /// UIKit reports is the content moving, not the finger or a fling: it
    /// never counts as a fling reaching the bottom (V5-2).
    private var contentShrinking = false
    private var lastDidScrollY: CGFloat = 0

    private func setContentHeight(_ height: CGFloat) {
        let shrinking = height < scrollView.contentSize.height
        if shrinking { contentShrinking = true }
        scrollView.contentSize = CGSize(width: contentWidth, height: height)
        if shrinking { contentShrinking = false }
    }

    // Runs on every scroll frame.
    // perf-hot: 1ms
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        measured("did-scroll") { didScroll(scrollView) }
    }

    private func didScroll(_ scrollView: UIScrollView) {
        #if DEBUG
        let stepStart = CACurrentMediaTime()
        defer { scrollMeter.step(start: stepStart, end: CACurrentMediaTime(), active: scroll.isInteracting) }
        #endif
        updateBottomFade()
        defer { readerHoldMayEnd() }
        applyTopBounce()
        guard !model.isTUI else { return }
        // The letterbox note moves with the rows above it (O(1), no text built).
        positionHostGridNote()
        if scrollView.isTracking, !pinningDrag {
            dragPin.moved(fingerY: scrollView.panGestureRecognizer.location(in: view).y,
                          keyboardTop: keyboardDock.guide.layoutFrame.minY)
            // The keyboard now follows the finger: back on the prompt (M6).
            if dragPinsToComposer { scroll.keyboardDragPinned() }
        }
        if dragPinsToComposer, scrollView.isTracking, !pinningDrag,
           scrollView.panGestureRecognizer.translation(in: view).y > 0 {
            // Dismissing the keyboard: the prompt stays on the composer.
            let target = maxOffsetY
            if abs(scrollView.contentOffset.y - target) > 0.5 {
                pinningDrag = true
                scrollView.contentOffset.y = target
                pinningDrag = false
            }
            updateViewport(visibleMinY: scrollView.contentOffset.y)
            return
        }
        // Not while a replay is parsed: the request takes Ghostty's lock, which the parser holds,
        // for rows that are being rebuilt.
        if !replayGate.isReplaying { updateViewport(visibleMinY: scrollView.contentOffset.y) }
        // A page moved past the frame's rows takes the frame with it, and gives it back once inside them (`surfaceTop`).
        if gestureOwnsPage || pageOutranFrame { place(atRow: presentedTop) }
        coverStill()
        if !settingOffset { scroll.scrolled(offsetY: scrollView.contentOffset.y, bottomOffsetY: maxOffsetY) }
        // The page's speed, and a deceleration that ran into the oldest row held with older rows on the Mac.
        let scrolledAt = CACurrentMediaTime()
        let speedBefore = pageSpeed.speed
        if settingOffset {
            pageSpeed.contentMoved(by: scrollView.contentOffset.y - lastDidScrollY)
        } else {
            pageSpeed.moved(to: scrollView.contentOffset.y, at: scrolledAt)
        }
        if topEdgeHit == nil, !settingOffset, !scrollView.isTracking, speedBefore < 0,
           scrollView.isDecelerating ? scrollView.contentOffset.y < -scrollView.contentInset.top - 0.5
               : fling != nil && scrollView.contentOffset.y <= -scrollView.contentInset.top + 0.5,
           olderRowsExist {
            topEdgeHit = (scrolledAt, speedBefore)
            let waiting = olderFetchOut ? "asked for" : rebuild?.olderRows == true ? "being replayed" : "not asked for"
            sizingLog.notice("scroll: a fling ran into the oldest row held at \(Int(speedBefore), privacy: .public) pt/s (\(self.model.session.historyRowsOmitted, privacy: .public) older rows on the Mac, \(waiting, privacy: .public))")
            probeNote(String(format: "a fling ran into the oldest row held at %.0f pt/s: %d older rows on the Mac, %@", speedBefore, model.session.historyRowsOmitted, waiting))
        }
        // The reader moved to within a screen of the oldest row held: a Mac
        // terminal that attached with its latest screen first brings older
        // rows (never for the page's own placement or a short document).
        // A finger on the page asks at once; a fling asks when it ends
        // (`olderRowsWanted`), since the replay's reset would stop it.
        // (`olderRowsLead` pages ahead: the rows are in before the reader reaches the oldest.
        // Their replay goes under the finger or the fling without stopping it, `placeRebuiltRows`.)
        // Asked by where the gesture has the page when the rows can be in (`TerminalOlderRowsPlan`),
        // and for as many rows as that takes: asked by where the page is, a reader flicking up
        // was at the oldest row held 50 to 100 ms after the ask, every 2,000 rows.
        if !settingOffset, gestureOwnsPage, !olderFetchOut {
            let reach = Self.olderRowsByPlace ? scrollView.contentOffset.y
                : olderRowsPlan.reach(offsetY: scrollView.contentOffset.y, speed: pageSpeed.speed, pace: pageSpeed.pace)
            let wanted = olderRowsPlan.rowsWanted(reach: reach, topY: -scrollView.contentInset.top,
                                                  lead: Self.olderRowsLead * scrollView.bounds.height, rowHeight: cell.height)
            // Refused (a key on its way, an attach still out): asked again when the gesture ends.
            if wanted > 0, !askForOlderRows(scrollView.isTracking ? "under a finger" : "mid-fling", wanting: wanted) { olderRowsWanted = true }
        }
        // A fling that reaches the bottom follows from there: while output
        // streams the deceleration would otherwise run on against a growing
        // end and leave the page short of it. The fling keeps its rubber
        // band past the end (it used to be stopped dead here, so a fling into
        // the bottom had no bounce while a drag past it did): UIKit owns the
        // page until the deceleration ends (applyScroll leaves it alone),
        // then the end of the deceleration places the page at the end.
        // Only a fling moving toward newer rows reaches the bottom; a prune
        // shrinking the document under it does not (V5-2: logged in the same
        // millisecond as a prune, a fling up from the live bottom snapped
        // back to following).
        let movingDown = scrollView.contentOffset.y > lastDidScrollY + 0.01
        lastDidScrollY = scrollView.contentOffset.y
        if !settingOffset, !contentShrinking, movingDown, scroll.isInteracting, !scrollView.isTracking, scrollView.isDecelerating,
           scrollView.contentOffset.y >= maxOffsetY - 0.5 {
            #if DEBUG
            sizingLog.notice("scroll: a fling reached the bottom -> following (bounce kept)")
            #endif
            scroll.flingReachedBottom()
            bandAtBottom = true
        }
        // The band is over once the end is below the page again, which output does within a few
        // frames. What is left of the deceleration ran on short of a growing end: after the scroll
        // indicator was let go at the newest rows the page went 1 to 4 pt a frame for two seconds,
        // up to 119 rows behind them, and then jumped there. It ends here and the page follows,
        // from rows the frame on screen shows (a frame behind, it ends a tick later).
        if bandAtBottom, !settingOffset, scroll.isFollowing, scrollView.isDecelerating, !scrollView.isTracking,
           scrollView.contentOffset.y < maxOffsetY - 0.5, scrollView.contentOffset.y <= frameReach + 0.5 {
            endingSpring = true
            settingOffset = true
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
            settingOffset = false
            endingSpring = false
            settleScroll()
        }
        // The rubber band past the top of a short scrollback is not a scroll
        // away from the prompt (verify/jump-button.md).
        placeScrollButton()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        self.scrollView.gestureBegan()
        holdFullRate()
        if rebuild != nil { rebuildTouched = true }
        // A reader who already scrolled up keeps scrolling normally.
        // Pinned only once the touch reaches the keyboard (R3-1).
        dragPin.began(following: following, keyboardUp: model.keyboardVisible, isTUI: model.isTUI)
        // A fling of the screen's own that the finger caught ends first: its end settles the
        // scroll model, and settled after `began` it left the model reading at the catch point
        // with the finger down, so the page went back there when the finger's gesture ended.
        fling?.stop()
        fling = nil
        // A finger owns the offset until it lifts (or the deceleration ends).
        scroll.began()
        bandAtBottom = false
        restoredMark = nil
        dropPendingRestore()
        placesFromReport = false
        // A finger owns the page: a move waiting for its frame is dropped
        // (the next one measures its own wait).
        followAwaitsPresent = false
        awaitStarted = nil
        fling?.stop()
        fling = nil
        stopGlide()
        // A finger caught the fling: it asks for older rows itself if it
        // drags near the top.
        olderRowsWanted = false
        topEdgeHit = nil
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        let pinned = dragPinsToComposer
        dragPin.ended()
        if pinned {
            // The keyboard drag ended on the prompt.
            scroll.jumpToBottom()
            applyScroll()
        } else if !decelerate {
            settleScroll()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        // Ended by the screen for a fling of its own: the gesture goes on.
        if endingSpring || fling != nil { return }
        settleScroll()
    }

    /// The finger lifted (or the deceleration ended): follow within two rows
    /// of the bottom, else read here, anchored to the top row.
    /// DEBUG A/B (`-CmuxMobileLegacyInteraction`): full batches and measures during a
    /// gesture, as before the 2026-10-14 smoothness fix.
    #if DEBUG
    static let legacyInteraction = CommandLine.arguments.contains("-CmuxMobileLegacyInteraction")
    #else
    static let legacyInteraction = false
    #endif

    /// The document grew without a measure during a gesture (updateDocument).
    private var measureAfterGesture = false
    /// A fling reached the bottom and the page follows, while UIKit still has it in its rubber band there (`didScroll`).
    private var bandAtBottom = false

    private func settleScroll() {
        bandAtBottom = false
        #if DEBUG
        if scrollMeter.frames > 0 {
            sizingLog.notice("scroll pacing: \(self.scrollMeter.frames, privacy: .public) frames, longest \(String(format: "%.1f", self.scrollMeter.longestMs), privacy: .public) ms, \(self.scrollMeter.over17, privacy: .public) over 17 ms, longest main-thread step \(String(format: "%.1f", self.scrollMeter.longestStepMs), privacy: .public) ms")
        }
        scrollMeter = ScrollMeter()
        #endif
        let olderWanted = olderRowsWanted
        olderRowsWanted = false
        pageSpeed.rested()
        if let hit = topEdgeHit {
            // The page sprang back and rests at a row that is not the start of the history.
            topEdgeHit = nil
            sizingLog.notice("scroll: a fling stopped at the oldest row held (\(Int(hit.speed), privacy: .public) pt/s there, \(Int((CACurrentMediaTime() - hit.at) * 1000), privacy: .public) ms ago)")
            probeNote(String(format: "a fling stopped at the oldest row held (%.0f pt/s there, %d ms ago); %@", hit.speed, Int((CACurrentMediaTime() - hit.at) * 1000), probeTopRow))
        }
        guard !model.isTUI, cell.height > 0 else { return }
        if olderWanted, scrollView.contentOffset.y < -scrollView.contentInset.top + Self.olderRowsLead * scrollView.bounds.height {
            askForOlderRows("as the gesture ended")
        }
        scroll.settled(offsetY: scrollView.contentOffset.y, bottomOffsetY: maxOffsetY, layout: document, rowHeight: cell.height)
        if mirrorIsFull, scrollView.contentOffset.y < -scrollView.contentInset.top + cell.height {
            probeNote(String(format: "at rest at the oldest row of a full mirror: off=%.0f (top %.0f), %d rows, state=%@; %@", scrollView.contentOffset.y,
                             -scrollView.contentInset.top, scrollbar.total, String(describing: scroll.state), probeTopRow))
        }
        if measureAfterGesture {
            measureAfterGesture = false
            outputSinceProbe = true
            updateDocument()
        }
        #if DEBUG
        sizingLog.notice("scroll: settled -> \(String(describing: self.scroll.state), privacy: .public) (offset \(Int(self.scrollView.contentOffset.y), privacy: .public), bottom \(Int(self.maxOffsetY), privacy: .public))")
        probeNote(String(format: "settled -> %@ (off=%.0f of %.0f, %.1f rows above the bottom)", String(describing: scroll.state),
                         scrollView.contentOffset.y, maxOffsetY, (maxOffsetY - scrollView.contentOffset.y) / cell.height))
        #endif
        applyScroll()
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint,
                                   targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        // No fling away from the prompt after a pinned dismissal.
        if dragPinsToComposer { targetContentOffset.pointee = scrollView.contentOffset }
    }

    /// A reader's rows are being put back (`puttingReaderBack`).
    private var placingReader = false

    /// Puts a reader back on their rows after a replay, in one step. On the way the page can be
    /// clamped to the end of a shorter document and moved back (the place is no longer kept by
    /// then): Jump to bottom was hidden and shown inside the step. It is decided once, by where
    /// the page ends up.
    private func puttingReaderBack(_ place: () -> Void) {
        guard !placingReader else { return place() }
        placingReader = true
        place()
        placingReader = false
        // (A move that waits for its frame decides once it is made: the page is not there yet.)
        if !model.isTUI, !followAwaitsPresent { placeScrollButton() }
    }

    /// Jump to bottom for where the page is. Not while a reader's rows are being rebuilt: a
    /// reset's replay takes the scroll model back to the prompt until their place is put back
    /// (`restoreReadingMark`), but the reader has gone nowhere. The row left, the composer
    /// shrank, and both came back at every arrival of older rows under a reader at rest
    /// (Aziz, 2026-12-15, "a blinking-ish effect").
    private func placeScrollButton() {
        if placingReader { return }
        if model.isScrolledUp, readingMark != nil || pendingRestore != nil { return }
        setScrollButton(visible: scrollButtonVisibility.update(
            offsetY: scrollView.contentOffset.y, minOffsetY: -scrollView.contentInset.top, maxOffsetY: maxOffsetY))
    }

    #if DEBUG
    /// The row hidden and shown in one step, as by a page a rebuild clamps to its end and moves back.
    func hideAndShowJumpRow() {
        setScrollButton(visible: false)
        placeScrollButton()
        probeNote("jump row hidden and shown in one step (scrolled up \(model.isScrolledUp), row shown \(jumpRowShown))")
    }
    #endif

    private func setScrollButton(visible requested: Bool) {
        // Following (a Jump to bottom tap, typing) hides the row at once,
        // while the page may still wait for the end's frame: the composer
        // shrinks before the page lands, not in the frames after (qa11 wt-fling-b).
        let visible = requested && !following && glide?.edge != .bottom
        guard model.isScrolledUp != visible else { return }
        model.isScrolledUp = visible
        probeNote("jump to bottom \(visible ? "shown" : "hidden") (state=\(scroll.state))")
        // The stack's top row shows Jump to bottom (`TerminalJumpToBottomRow`).
        // A hide is laid out now, in this transaction, so the frame that
        // shows the moved rows never still draws the row (round 11 N4: 4 of
        // 250 jumps drew it on the first moved frame; SwiftUI's own pass
        // came one frame later).
        guard !visible, let host = jumpRowHost?.view else { return }
        UIView.performWithoutAnimation {
            // SwiftUI's pass now; the pill and its row go here.
            host.setNeedsLayout()
            host.layoutIfNeeded()
            setJumpPill(shown: false)
            setJumpRowSpace()
        }
        // Counted once they are gone: a show that follows in this turn, or came inside that pass,
        // is a change to the row's view by the count.
        model.jumpRowHides += 1
        updateBottomBacking()
    }

    /// Jump to bottom: one tap lands at the live bottom and follows, whatever
    /// the page is doing (user report 2026-10-14: mid-fling the tap did
    /// nothing, since UIKit's deceleration kept the offset). The deceleration
    /// stops and a drag in progress is cancelled, so nothing else owns the page.
    func scrollToBottom(animated: Bool) {
        dropReadersPlace()
        fling?.stop()
        fling = nil
        stopGlide()
        settingOffset = true
        scrollView.haltScrollMomentum()
        settingOffset = false
        // An animated scroll to the live bottom (CMUX-10: the tap snapped
        // there). Reduce Motion, a TUI or a page already at the bottom keep
        // the direct move.
        if animated, !UIAccessibility.isReduceMotionEnabled, !model.isTUI, cell.height > 0,
           maxOffsetY - scrollView.contentOffset.y > cell.height {
            startGlide()
            return
        }
        scroll.jumpToBottom()
        setScrollButton(visible: false)
        applyScroll()
        #if DEBUG
        sizingLog.notice("scroll: jump to bottom (decelerating \(self.scrollView.isDecelerating, privacy: .public), tracking \(self.scrollView.isTracking, privacy: .public)) -> offset \(Int(self.scrollView.contentOffset.y), privacy: .public) of \(Int(self.maxOffsetY), privacy: .public)")
        #endif
    }

    /// Glides to the live bottom over one short ease-out, per display frame
    /// through the same delegate path as a fling (the rows the page passes
    /// are asked for as it moves). Far up, it starts a glide's length above
    /// the bottom once that frame is drawn, so the page never shows rows it
    /// has not rendered. A drag, typing, find, Scroll to Top, a selection's
    /// autoscroll, a reset or a full-screen app stops it (a tap does not, and
    /// opens no link while it runs); its end follows the bottom, as the
    /// direct jump did.
    private func startGlide(to edge: EdgeGlide.Edge = .bottom) {
        // The page is owned by the glide: no settle, no placement (applyScroll).
        scroll.began()
        let viewport = max(scrollView.bounds.height, 1)
        let distance = viewport * EdgeGlide.maxViewports
        let animator = EdgeGlide(
            scrollView: scrollView, edge: edge,
            end: { [weak self] in
                guard let self else { return 0 }
                return edge == .bottom ? maxOffsetY : -scrollView.contentInset.top
            },
            reach: { [weak self] in
                guard let self else { return edge == .bottom ? .greatestFiniteMagnitude : -.greatestFiniteMagnitude }
                return edge == .bottom ? frameReach : frameReachTop
            },
            maxDistance: distance,
            covered: { [weak self] y in self?.targetCovered(y) ?? true },
            prepare: { [weak self] y in self?.updateViewport(visibleMinY: y) },
            // To the first row, from no lower than the first rows' frame shows down to the composer.
            farthest: { [weak self] in self?.frameReach ?? .greatestFiniteMagnitude })
        animator.onEnd = { [weak self] in
            guard let self, glide === animator else { return }
            glide = nil
            if edge == .top {
                landedAtFirstRow()
                return
            }
            scroll.jumpToBottom()
            // Output during the glide only grew the end (updateDocument);
            // measure it now, as a gesture's end does (settleScroll).
            if measureAfterGesture {
                measureAfterGesture = false
                outputSinceProbe = true
                updateDocument()
            }
            // As after output: a glide that ended on the frame's last rows, short of rows the
            // document already has, follows when their frame is presented. Sent through the
            // wait for an uncovered move instead, the page went up by the composer's height
            // for a frame (that wait shows the frame's rows nearest the target).
            applyScroll(fromOutput: true)
        }
        glide = animator
        // The pill goes at once: the stack is laid out before the first step,
        // so the glide aims at the bottom without it.
        if edge == .bottom { setScrollButton(visible: false) }
        animator.start()
        #if DEBUG
        sizingLog.notice("scroll: jump to \(edge == .bottom ? "bottom" : "the first row", privacy: .public), glide from \(Int(self.scrollView.contentOffset.y), privacy: .public) to \(Int(edge == .bottom ? self.maxOffsetY : -self.scrollView.contentInset.top), privacy: .public)")
        probeNote(String(format: "jump to %@: glide from %.0f", edge == .bottom ? "bottom" : "the first row", scrollView.contentOffset.y))
        #endif
    }

    /// The status bar's tap. UIKit's own scroll to the top crosses the whole session in 0.4 s
    /// (7,000 pt in its first frame on a phone with 3,100 rows): the page was its background for
    /// 6 frames and then 12 frames of rows that were not where they belong (Aziz, 2026-12-21).
    /// The screen takes the page to the first row the phone holds itself, as Jump to bottom takes
    /// it to the last: the frame of those rows first, then a short glide onto them. A
    /// full-screen app's page has no rows above it and stays UIKit's.
    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        guard !model.isTUI, document != nil, cell.height > 0 else { return true }
        jumpToFirstRow()
        return false
    }

    private func jumpToFirstRow() {
        guard scrollView.contentOffset.y > -scrollView.contentInset.top + 0.5 else { return }
        dropPendingRestore()
        fling?.stop()
        fling = nil
        stopGlide()
        settingOffset = true
        scrollView.haltScrollMomentum()
        settingOffset = false
        // Reduce Motion: no glide. The deceleration or glide the tap ended reads where it
        // stopped first: a page mid-gesture takes no reveal, and UIKit was told not to scroll.
        guard !UIAccessibility.isReduceMotionEnabled else {
            scroll.settled(offsetY: scrollView.contentOffset.y, bottomOffsetY: maxOffsetY, layout: document, rowHeight: cell.height)
            return scrollToTop()
        }
        startGlide(to: .top)
    }

    /// The glide to the first row ended: the page reads there, and rows older than the phone
    /// holds are asked for as at the end of a fling into it.
    private func landedAtFirstRow() {
        // The glide's own `interacting` ends as a gesture's does, and the page then reads at the
        // first row by name. A glide that ended short of it (its frame never came), or one a
        // reset set following meanwhile, gets there as the menu's Scroll to Top does.
        scroll.settled(offsetY: scrollView.contentOffset.y, bottomOffsetY: maxOffsetY, layout: document, rowHeight: cell.height)
        if let document { scroll.reveal(row: document.originRow, delta: -scrollView.contentInset.top) }
        placesFromReport = false
        if measureAfterGesture {
            measureAfterGesture = false
            outputSinceProbe = true
            updateDocument()
        }
        if olderRowsExist { askForOlderRows("as the jump to the first row ended") }
        placeScrollButton()
        applyScroll()
    }

    /// The highest offset whose page the frame on screen covers from under the bar (content y):
    /// a glide to the first row goes no higher (`EdgeGlide`).
    private var frameReachTop: CGFloat {
        surface.frame.minY - scrollView.contentInset.top
    }

    /// The lowest offset whose rows the frame on screen shows down to the composer (content y).
    /// While output streams, rows are parsed a display frame or more before the frame that draws
    /// them is presented, so the document's end is below it (`EdgeGlide`).
    private var frameReach: CGFloat {
        surface.frame.maxY - legibleHeight
    }

    /// The page's height down to the key row and composer (or the keyboard): the rows a reader
    /// sees. The rest of the page is under the stack's solid backing. The interim and fallback
    /// offsets of a waiting move (`TerminalScrollGate`) are measured by it: by the page's full
    /// height, rows parsed since the frame on screen (they are under the stack until their frame
    /// comes) counted as rows that frame does not show, and a following page went back up by the
    /// stack's height for a frame (102 pt once in about 6 runs of a finger scroll under a busy agent).
    private var legibleHeight: CGFloat {
        scrollView.bounds.height - scrollView.contentInset.bottom
    }

    /// Stops Jump to bottom's glide where it is. The caller sets the state;
    /// `thenFollow` leaves it following first (the glide's own `interacting`
    /// would refuse a reveal: find, Scroll to Top).
    private func stopGlide(thenFollow: Bool = false) {
        guard let animator = glide else { return }
        glide = nil
        animator.cancel()
        if thenFollow { scroll.jumpToBottom() }
        readerHoldMayEnd()
    }


    /// DEBUG demo: a decelerating fling with UIScrollView's normal rate, driven
    /// per display frame through the same delegate path as a finger fling.
    func fling(velocity: CGFloat) {
        placesFromReport = false
        fling?.stop()
        let animator = FlingAnimator(scrollView: scrollView, velocity: velocity, minY: -scrollView.contentInset.top, maxY: maxOffsetY)
        scroll.began()
        animator.onEnd = { [weak self] in
            self?.fling = nil
            self?.settleScroll()
        }
        fling = animator
        animator.start()
    }

    /// DEBUG demo: a fling up from here that runs out half a screen below the
    /// top of the rows held, slowing through the last screen the way a
    /// reader's fling into the top does (`historyfling`). The demo fling
    /// keeps `velocity * 0.998^ms`, so it travels `velocity / 2.002` points.
    func flingToNearTop(leaving pages: CGFloat = 0.5) {
        let distance = scrollView.contentOffset.y + scrollView.contentInset.top - scrollView.bounds.height * pages
        guard distance > 0 else { return }
        fling(velocity: -distance * 2.002)
    }

    // MARK: Keyboard

    @objc private func tuiTapped(_ tap: UITapGestureRecognizer) {
        // A tap makes this phone the active device (Prefer the active device).
        model.session.noteInteraction()
        // A tap that ends a selection only ends it, as in the shell.
        if selection.selection == nil, tuiSelection.selection == nil, model.isTUI, surface.superview === tuiHost {
            // A touch that is part of scrolling the app is never its click
            // (a thumb flicking a transcript clicked the rows it landed on).
            let verdict = tuiScroll.tapVerdict(at: tap.location(in: tuiClip))
            if verdict == .ignore { return }
            // A link opens unless the app asked for the mouse: then the tap is its click.
            if !surface.capturesMouse, let url = tuiLink(at: tap.location(in: tuiHost)) {
                // The selection's Open Link path, so a tap and the menu open a link one way.
                tuiSelection.openLink?(url, .tap)
                return
            }
            if verdict == .click { surface.click(at: tap.location(in: surface)) }
        }
        terminalTapped()
    }

    /// A tap on the shell's rows: a web link opens where it can be reached (a public page on
    /// this iPhone, a dev server on the Mac); anywhere else the terminal takes the keyboard.
    @objc private func shellTapped(_ tap: UITapGestureRecognizer) {
        if !tapStoppedScroll, selection.selection == nil, tuiSelection.selection == nil, !model.isTUI,
           let url = shellLink(at: drawnPoint(tap.location(in: scrollView))) {
            model.session.noteInteraction()
            // The selection's Open Link path, so a tap and the menu open a link one way.
            selection.openLink?(url, .tap)
            return
        }
        terminalTapped()
    }

    /// The link a tap at `point` (scroll view content) on the shell's rows opens: the OSC 8
    /// link the program set on the tapped cell (a page, or a file the Mac opens), else the web
    /// link in the text of the cell's row and the rows a program may have broken it across.
    private func shellLink(at point: CGPoint) -> URL? {
        guard let cell = selection.cellAt(point),
              selection.rectFor(cell).insetBy(dx: -2, dy: -2).contains(point) else { return nil }
        if let row = rowReader.space.viewport(TerminalAbsoluteRow(cell.row))?.index,
           let url = surface.tapLink(atViewport: TerminalCellPoint(row: row, column: cell.column)) {
            return url
        }
        return shellTextLink(at: cell).flatMap { $0.isWeb ? $0.url : nil }
    }

    /// The link of any kind (a page, a file) that covers `cell` on the shell's rows: the cell's
    /// row and the rows a program may have broken the link across.
    private func shellTextLink(at cell: TerminalCellPoint) -> TerminalLink? {
        guard let document else { return nil }
        let first = max(document.originRow, cell.row - TerminalLinkFinder.reach)
        let last = min(document.endRow - 1, cell.row + TerminalLinkFinder.reach)
        guard last >= first, (first...last).contains(cell.row) else { return nil }
        let reader = rowReader
        let rows = (first...last).map { reader.text(TerminalAbsoluteRow($0)) ?? "" }
        return TerminalLinkFinder(rows: rows, firstRow: first, columns: max(1, surface.grid.columns))
            .link(row: cell.row, column: cell.column)
    }

    /// The link a tap at `point` (TUI host) on a full-screen app's screen opens: the OSC 8
    /// link on the tapped cell, else the web link in the text there.
    private func tuiLink(at point: CGPoint) -> URL? {
        guard let cell = tuiSelection.cellAt(point), tuiSelection.rectFor(cell).insetBy(dx: -2, dy: -2).contains(point) else { return nil }
        if let url = surface.tapLink(atViewport: cell) { return url }  // viewport rows here
        return tuiTextLink(at: cell).flatMap { $0.isWeb ? $0.url : nil }
    }

    /// The link of any kind that covers `cell` (a viewport row) on a full-screen app's screen.
    private func tuiTextLink(at cell: TerminalCellPoint) -> TerminalLink? {
        let first = max(0, cell.row - TerminalLinkFinder.reach)
        let last = min(surface.grid.rows - 1, cell.row + TerminalLinkFinder.reach)
        guard last >= first, (first...last).contains(cell.row) else { return nil }
        let rows = (first...last).map { tuiSelection.rowText($0) ?? "" }
        return TerminalLinkFinder(rows: rows, firstRow: first, columns: max(1, surface.grid.columns))
            .link(row: cell.row, column: cell.column)
    }

    /// The one link `selection` touches (``TerminalSelectionLink``): a link in the text of
    /// its rows (with ``TerminalLinkFinder/reach`` rows around them, for a URL a program
    /// broke over rows), or an OSC 8 link under one of its cells that Ghostty's viewport
    /// shows. `rows` are the rows there are; `viewportRow` maps a selection row to
    /// Ghostty's viewport (nil off it).
    private func selectionLink(in selection: TerminalTextSelection, rows: Range<Int>, rowText: (Int) -> String?,
                      viewportRow: (Int) -> Int?) -> URL? {
        let columns = max(1, surface.grid.columns)
        let spans = selection.rowSpans(columns: columns)
        guard spans.count <= TerminalLinkFinder.selectionRowLimit, !rows.isEmpty else { return nil }
        let first = max(rows.lowerBound, selection.start.row - TerminalLinkFinder.reach)
        let last = min(rows.upperBound - 1, selection.end.row + TerminalLinkFinder.reach)
        guard last >= first else { return nil }
        let text = (first...last).map { rowText($0) ?? "" }
        let textLinks = TerminalLinkFinder(rows: text, firstRow: first, columns: columns).links(touching: spans)
        let cells = spans.flatMap { span -> [TerminalCellPoint] in
            guard let row = viewportRow(span.row) else { return [] }
            return span.columns.map { TerminalCellPoint(row: row, column: $0) }
        }
        return TerminalSelectionLink.resolve(hyperlinks: surface.hyperlinks(at: cells), textLinks: textLinks)
    }

    // MARK: Find

    /// Find… (the page menu, Cmd-F).
    func presentFind() {
        copyMode.exit()
        selection.clear()
        tuiSelection.clear()
        if !finder.isActive {
            findRestore = (composerPresented: model.composerPresented, terminalHadFocus: surface.isFirstResponder)
            finder.begin()
            model.findActive = true
            // The bar stands where the composer stands: a hidden toolbar or a closed composer opens.
            model.setChromeHidden(false)
            model.composerPresented = true
            dockChanged()
            // The last query, as the Mac's bar keeps it.
            if !model.findQuery.isEmpty { finder.search(model.findQuery) }
        }
        model.findFocusRequest += 1
    }

    /// What Find took over, to give back when it ends.
    private var findRestore: (composerPresented: Bool, terminalHadFocus: Bool)?

    /// Hide Find Bar (the bar's close button, Escape): the composer is back in its place, and a
    /// keyboard the bar's field held goes back to what had it.
    func dismissFind() {
        guard finder.isActive else { return }
        let restore = findRestore
        findRestore = nil
        let fieldHadKeyboard = model.findFocused
        let toTerminal = restore?.terminalHadFocus == true || restore?.composerPresented == false
        // The terminal takes the keyboard before the field goes: it never dips.
        if fieldHadKeyboard, toTerminal { focusTerminal() }
        finder.end()
        model.findActive = false
        model.findFocused = false
        if restore?.composerPresented == false { model.composerPresented = false }
        dockChanged()
        if fieldHadKeyboard, !toTerminal { model.focusComposer() }
    }

    /// Find Next / Find Previous: opens the bar first when it is closed.
    func findStep(forward: Bool) {
        guard finder.isActive else { return presentFind() }
        finder.step(forward: forward)
    }

    func findQueryChanged(_ query: String) {
        guard finder.isActive else { return }
        finder.search(query)
    }

    private func installFind() {
        finder.readRows = { [weak self] in
            guard let self, cell.height > 0 else { return nil }
            let columns = max(1, surface.grid.columns)
            if model.isTUI {
                // A full-screen app: its screen only (it has no scrollback).
                let rows = (0..<max(0, surface.grid.rows)).map { self.tuiSelection.rowText($0) ?? "" }
                return (rows, Array(repeating: false, count: rows.count), 0, columns)
            }
            // The shell: every row the phone holds, scrollback included, numbered like the scrollbar.
            guard let screen = surface.screenRows() else { return nil }
            return (screen.rows, screen.wraps, 0, columns)
        }
        finder.rectFor = { [weak self] point in
            guard let self else { return .zero }
            return model.isTUI ? tuiSelection.rectFor(point) : selection.rectFor(point)
        }
        finder.drawnRows = { [weak self] in
            guard let self else { return 0..<0 }
            if model.isTUI { return 0..<max(0, surface.grid.rows) }
            return presentedTop..<(presentedTop + max(surface.grid.rows, surfaceRows))
        }
        finder.highlightHost = { [weak self] in
            guard let self else { return nil }
            return model.isTUI ? tuiHost : scrollView
        }
        finder.reveal = { [weak self] match in self?.revealFindMatch(match) }
        finder.changed = { [weak self] in
            guard let self else { return }
            model.findCount = finder.results.matches.count
            model.findSelected = finder.results.matches.isEmpty ? nil : finder.results.selected
        }
    }

    /// Scrolls the shell so `match` shows, a third of the way down the rows, unless it
    /// shows already. A full-screen app's matches are all on its screen.
    private func revealFindMatch(_ match: TerminalFindResults.Match) {
        reveal(row: match.row)
    }

    /// Scrolls the shell so `row` shows, a third of the way down the rows, unless it shows already.
    private func reveal(row: Int) {
        guard !model.isTUI, let document, cell.height > 0 else { return }
        let rowY = document.contentY(ofRow: row, cellHeight: cell.height)
        let visibleTop = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        let visibleBottom = scrollView.contentOffset.y + scrollView.bounds.height - scrollView.adjustedContentInset.bottom
        if rowY >= visibleTop, rowY + cell.height <= visibleBottom { return }
        let visibleRows = max(1, Int((visibleBottom - visibleTop) / cell.height))
        let top = max(document.originRow, row - visibleRows / 3)
        let topY = document.contentY(ofRow: top, cellHeight: cell.height) - scrollView.adjustedContentInset.top
        fling?.stop()
        fling = nil
        stopGlide(thenFollow: true)
        if topY >= maxOffsetY - 0.5 {
            scroll.jumpToBottom()
        } else {
            // The top row and how far above it the page starts (the top inset at the document's top).
            scroll.reveal(row: top, delta: topY - document.contentY(ofRow: top, cellHeight: cell.height))
        }
        placesFromReport = false
        applyScroll()
    }

    // MARK: Copy Mode, Select All, Scroll to Top

    private func installCopyMode() {
        // Centered on the composer stack, which keeps between the page's side insets.
        copyMode.install(in: view, above: bottomStack.topAnchor, centerX: bottomStack.centerXAnchor)
        copyMode.isAvailable = { [weak self] in
            guard let self else { return false }
            return !model.isTUI && document != nil && cell.height > 0
        }
        copyMode.documentRows = { [weak self] in self?.selection.documentRows() ?? 0..<0 }
        copyMode.columns = { [weak self] in max(1, self?.surface.grid.columns ?? 1) }
        copyMode.rowText = { [weak self] row in self?.copyModeRowText(row) ?? "" }
        copyMode.reveal = { [weak self] row in self?.reveal(row: row) }
        copyMode.draw = { [weak self] selection, handles in self?.selection.show(selection, handles: handles) }
        copyMode.text = { [weak self] start, end in self?.selection.text(start, end) }
        copyMode.activeChanged = { [weak self] active in
            self?.model.copyModeActive = active
            if !active { self?.copyModeRows = nil }
        }
        copyMode.ended = { [weak self] restoreFocus in
            if restoreFocus { self?.focusTerminal() }
        }
        selection.selectionChanged = { [weak self] selection in self?.copyMode.selectionChanged(selection) }
    }

    /// A row's text for Copy Mode: the rows Ghostty holds, else the whole screen read once.
    private func copyModeRowText(_ row: Int) -> String {
        if let text = rowReader.text(TerminalAbsoluteRow(row)) { return text }
        let key = [scrollbar.total, scrollbar.offset]
        if copyModeRows?.key != key, let screen = surface.screenRows() { copyModeRows = (key, screen.rows) }
        guard let rows = copyModeRows?.rows, rows.indices.contains(row) else { return "" }
        return rows[row]
    }

    /// Select Text… (the page menu): Copy Mode with the cursor's row selected.
    func presentCopyMode() {
        dismissFind()
        tuiSelection.clear()
        copyMode.enter(selectLine: true, terminalHadFocus: surface.isFirstResponder)
    }

    /// The Mac's Toggle Copy Mode (Shift-Cmd-M).
    @objc func toggleCopyMode() {
        guard !copyMode.isActive else { return copyMode.exit() }
        dismissFind()
        tuiSelection.clear()
        copyMode.enter(selectLine: false, terminalHadFocus: surface.isFirstResponder)
    }

    /// The Mac's Select All: every row, scrollback included, with Copy in the edit menu
    /// (a full-screen app: its screen).
    func selectAllText() {
        copyMode.exit()
        if model.isTUI { tuiSelection.selectAll() } else { selection.selectAll() }
    }

    /// The Mac's Scroll to Top: the first row the phone holds. The page stops following.
    func scrollToTop() {
        guard !model.isTUI, let document, cell.height > 0 else { return }
        fling?.stop()
        fling = nil
        stopGlide(thenFollow: true)
        scroll.reveal(row: document.originRow, delta: -scrollView.adjustedContentInset.top)
        placesFromReport = false
        applyScroll()
    }

    /// The Mac's Send Text…: a field whose text is typed into the terminal as is, no Return.
    func presentSendText() {
        guard presentedViewController == nil else { return }
        let alert = UIAlertController(title: String(localized: "Send Text"),
                                      message: String(localized: "Typed into the terminal as is, without Return."),
                                      preferredStyle: .alert)
        alert.addTextField { field in
            field.placeholder = String(localized: "Text")
            field.autocapitalizationType = .none
            field.autocorrectionType = .no
            field.accessibilityIdentifier = "terminal.sendText.field"
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        let send = UIAlertAction(title: String(localized: "Send"), style: .default) { @MainActor [weak self, weak alert] _ in
            guard let text = alert?.textFields?.first?.text else { return }
            self?.model.sendText(text)
        }
        alert.addAction(send)
        alert.preferredAction = send
        present(alert, animated: true)
    }

    override var keyCommands: [UIKeyCommand]? {
        let toggle = UIKeyCommand(title: String(localized: "Toggle Copy Mode"), action: #selector(toggleCopyMode),
                                  input: "m", modifierFlags: [.command, .shift])
        toggle.wantsPriorityOverSystemBehavior = true
        return [toggle]
    }

    // MARK: Find commands

    // The system's Find, Find Next and Find Previous (Cmd-F, Cmd-G, Shift-Cmd-G): the
    // standard responder actions, so the system's own key commands reach the terminal
    // from the surface or the composer.
    override func find(_ sender: Any?) { presentFind() }
    override func findNext(_ sender: Any?) { findStep(forward: true) }
    override func findPrevious(_ sender: Any?) { findStep(forward: false) }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(find(_:)) || action == #selector(findNext(_:)) || action == #selector(findPrevious(_:)) {
            return started
        }
        return super.canPerformAction(action, withSender: sender)
    }

    #if DEBUG
    /// The terminal demo's tap (`-CmuxMobileTerminalDemoToggle tap`): the
    /// handler a tap on the terminal runs.
    func debugTapTerminal() { terminalTapped() }
    #endif

    @objc private func terminalTapped() {
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") { NSLog("mobileterm kbd tap t=%.3f first=%d", CACurrentMediaTime(), surface.isFirstResponder ? 1 : 0) }
        #endif
        model.session.noteInteraction()
        // A tap outside the menu ends a selection, like iOS text.
        if selection.selection != nil || tuiSelection.selection != nil {
            selection.clear()
            tuiSelection.clear()
            return
        }
        // A tap brings back what Hide Toolbar took away (classic). An open
        // composer gets the focus back, so the next compose key tap reads it
        // as focused and its draft is never closed by surprise.
        if model.chromeHidden {
            model.setChromeHidden(false)
            if model.composerPresented {
                model.focusComposer()
                return
            }
        }
        focusTerminal()
    }

    private func installSelection() {
        selection.isEnabled = { [weak self] in
            guard let self else { return false }
            return !self.model.isTUI && self.document != nil && self.cell.height > 0
        }
        selection.columns = { [weak self] in max(1, self?.surface.grid.columns ?? 1) }
        selection.documentRows = { [weak self] in
            guard let document = self?.document else { return 0..<0 }
            return document.originRow..<document.endRow
        }
        selection.cellAt = { [weak self] point in
            guard let self, let document, cell.height > 0, cell.width > 0 else { return nil }
            let padding = surface.gridPadding
            // Within the document and the rows the surface holds (a handle
            // stops at the edge of the rendered rows).
            let top = max(document.originRow, scrollbar.offset)
            let bottom = min(document.endRow, scrollbar.offset + surface.grid.rows) - 1
            guard bottom >= top else { return nil }
            let row = min(max(top, document.row(atContentY: point.y - padding.y, cellHeight: cell.height)), bottom)
            let column = Int(floor((point.x - Self.sidePadding - padding.x) / cell.width))
            return TerminalCellPoint(row: row, column: min(max(0, column), max(0, surface.grid.columns - 1)))
        }
        selection.rectFor = { [weak self] point in
            guard let self, let document else { return .zero }
            let padding = surface.gridPadding
            return CGRect(x: Self.sidePadding + padding.x + CGFloat(point.column) * cell.width,
                          y: document.contentY(ofRow: point.row, cellHeight: cell.height) + padding.y,
                          width: cell.width, height: cell.height)
        }
        // Rows go to Ghostty as viewport rows (absolute row - the viewport's
        // top): the rows the surface holds, the visible ones and the margins.
        selection.rowText = { [weak self] row in
            guard let self else { return nil }
            return rowReader.text(TerminalAbsoluteRow(row))
        }
        selection.text = { [weak self] start, end in
            guard let self, let document else { return nil }
            let columns = max(1, surface.grid.columns)
            // Select All: the whole screen, scrollback included.
            if start == TerminalCellPoint(row: document.originRow, column: 0),
               end == TerminalCellPoint(row: document.endRow - 1, column: columns - 1) {
                return surface.screenText()
            }
            let top = scrollbar.offset, last = surface.grid.rows - 1
            // Rows outside the ones the surface holds (a selection the edge
            // autoscroll carried across the scrollback): Ghostty clamps an
            // exact point to its grid, so read the whole screen once (G-14).
            if start.row < top || end.row > top + last {
                return surface.screenRows()?.text(from: start, to: end)
            }
            let from = TerminalCellPoint(row: min(max(0, start.row - top), last), column: start.row < top ? 0 : start.column)
            let to = TerminalCellPoint(row: min(max(0, end.row - top), last), column: end.row - top > last ? columns - 1 : end.column)
            return surface.viewportText(from: from, to: to)
        }
        selection.visibleBand = { [weak self] in
            guard let self else { return 0...0 }
            let top = scrollView.adjustedContentInset.top
            return top...max(top, scrollView.bounds.height - scrollView.adjustedContentInset.bottom)
        }
        selection.offsetRange = { [weak self] in
            guard let self else { return 0...0 }
            let lower = -scrollView.contentInset.top
            return lower...max(lower, maxOffsetY)
        }
        // The page reads while the selection scrolls it, like a finger drag.
        selection.autoscrollBegan = { [weak self] in
            guard let self else { return }
            fling?.stop()
            fling = nil
            stopGlide()
            placesFromReport = false
            restoredMark = nil
            scroll.began()
        }
        selection.autoscrollEnded = { [weak self] in self?.settleScroll() }
        selection.linkIn = { [weak self] current in
            guard let self, let document else { return nil }
            let reader = rowReader
            return selectionLink(in: current, rows: document.originRow..<document.endRow,
                        rowText: { reader.text(TerminalAbsoluteRow($0)) },
                        viewportRow: { reader.space.viewport(TerminalAbsoluteRow($0))?.index })
        }
        selection.linkAt = { [weak self] cell in self?.shellTextLink(at: cell) }
        selection.linkMenu = { [weak self] url in self?.model.linkMenu(url) ?? [] }
        selection.openLink = { [weak self] url, action in self?.model.openLink(url, action: action) }
        selection.drawnOffset = { [weak self] in self?.topBounceLift ?? 0 }
        selection.install(in: scrollView)
        if let press = selection.longPress {
            press.addTarget(self, action: #selector(selectionPressChanged(_:)))
        }
        installTUISelection()
    }

    /// The alternate screen's selection: viewport rows in the TUI host, the
    /// text read from the surface's viewport (no scrollback, no autoscroll).
    private func installTUISelection() {
        let geometry = { [weak self] () -> TerminalTUISelectionGeometry in
            guard let self else { return TerminalTUISelectionGeometry(cellSize: .zero, padding: .zero, rows: 0, columns: 0) }
            let padding = surface.gridPadding
            return TerminalTUISelectionGeometry(cellSize: CGSize(width: cell.width, height: cell.height),
                                                padding: CGPoint(x: padding.x - tuiPanX, y: padding.y - CGFloat(tuiRowShift) * cell.height),
                                                rows: surface.grid.rows, columns: surface.grid.columns)
        }
        tuiSelection.isEnabled = { [weak self] in
            guard let self else { return false }
            return model.isTUI && cell.height > 0 && surface.superview === tuiHost
        }
        tuiSelection.columns = { [weak self] in max(1, self?.surface.grid.columns ?? 1) }
        tuiSelection.documentRows = { [weak self] in 0..<max(0, self?.surface.grid.rows ?? 0) }
        tuiSelection.cellAt = { geometry().cell(at: $0) }
        tuiSelection.rectFor = { geometry().rect(for: $0) }
        tuiSelection.rowText = { [weak self] row in
            guard let self else { return nil }
            let last = max(0, surface.grid.columns - 1)
            return surface.viewportText(from: TerminalCellPoint(row: row, column: 0), to: TerminalCellPoint(row: row, column: last))
        }
        tuiSelection.text = { [weak self] start, end in self?.surface.viewportText(from: start, to: end) }
        tuiSelection.linkIn = { [weak self] current in
            guard let self else { return nil }
            // The alternate screen's rows are Ghostty's viewport rows.
            return selectionLink(in: current, rows: 0..<max(0, surface.grid.rows), rowText: { self.tuiSelection.rowText($0) },
                        viewportRow: { $0 })
        }
        tuiSelection.linkAt = { [weak self] cell in self?.tuiTextLink(at: cell) }
        tuiSelection.linkMenu = { [weak self] url in self?.model.linkMenu(url) ?? [] }
        tuiSelection.openLink = { [weak self] url, action in self?.model.openLink(url, action: action) }
        tuiSelection.install(in: tuiHost)
    }

    /// The alternate screen's drag: the app scrolls, the page stays pinned.
    private func installTUIScroll() {
        tuiScroll.isEnabled = { [weak self] in
            guard let self else { return false }
            return model.isTUI && surface.superview === tuiHost
        }
        tuiScroll.selectionOwns = { [weak self] touch in
            guard let self else { return false }
            if tuiSelection.isPressing { return true }
            return touch.map { tuiSelection.ownsTouch($0) } ?? false
        }
        // The rows move under a selection: it would point at other text.
        tuiScroll.dragBegan = { [weak self] in self?.tuiSelection.clear() }
        tuiScroll.install(in: tuiClip, surface: surface, tap: tuiTap)
    }

    /// While a long press selects, the page does not scroll under the finger.
    @objc private func selectionPressChanged(_ press: UILongPressGestureRecognizer) {
        switch press.state {
        case .began:
            scrollView.panGestureRecognizer.isEnabled = false
            scrollView.panGestureRecognizer.isEnabled = true
            scrollView.isScrollEnabled = false
        case .ended, .cancelled, .failed:
            scrollView.isScrollEnabled = true
        default:
            break
        }
    }

    func focusTerminal() {
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") { NSLog("mobileterm kbd focus t=%.3f first=%d", CACurrentMediaTime(), surface.isFirstResponder ? 1 : 0) }
        #endif
        model.directTyping = true
        surface.becomeFirstResponder()
    }

    func hideKeyboard() {
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") { NSLog("mobileterm kbd hide t=%.3f first=%d", CACurrentMediaTime(), surface.isFirstResponder ? 1 : 0) }
        #endif
        // Only this page's own fields (the surface, the composer). A terminal page beside the one
        // shown (live neighbours) sees every keyboard: one an agent chat raised made it hide "its"
        // keyboard from inside a SwiftUI update, which ended the chat's editing and hung the app
        // (I36, 2026-12-04).
        view.endEditing(true)
    }

    @objc private func keyboardWillShow(_ note: Notification) {
        // A back swipe carries the page and its keyboard away: the dock and the key row stay as they are.
        guard !keyboardDock.isHoldingForPop else { return }
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") { NSLog("mobileterm kbd willShow t=%.3f first=%d", CACurrentMediaTime(), surface.isFirstResponder ? 1 : 0) }
        #endif
        let notified = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
        let frame = keyboardDock.keyboardFrame(notified: notified, showing: true)
        dock.keyboardWillShow(visibleHeight: visibleKeyboardHeight(frame))
        setKeyBar(visible: dock.softKeyboard == .shown, note: note)
        measured("keyboard-will") { keyboardWillMove(note) }
    }

    @objc private func keyboardWillHide(_ note: Notification) {
        // A back swipe carries the page and its keyboard away: the dock and the key row stay as they are.
        guard !keyboardDock.isHoldingForPop else { return }
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") { NSLog("mobileterm kbd willHide t=%.3f first=%d", CACurrentMediaTime(), surface.isFirstResponder ? 1 : 0) }
        #endif
        dock.keyboardWillHide()
        setKeyBar(visible: false, note: note)
        measured("keyboard-will") { keyboardWillMove(note) }
    }

    @objc private func keyboardDidHide(_ note: Notification) {
        // A back swipe carries the page and its keyboard away: the dock and the key row stay as they are.
        guard !keyboardDock.isHoldingForPop else { return }
        #if DEBUG
        if CommandLine.arguments.contains("-CmuxMobileTermLog") { NSLog("mobileterm kbd didHide t=%.3f first=%d", CACurrentMediaTime(), surface.isFirstResponder ? 1 : 0) }
        #endif
        // A hide a newer show interrupted: the keyboard is on its way up, and
        // settling the stack now would lay it out against the hide.
        guard !isStale(note), !endsOnScreen(note, onScreen: true) else { return }
        dock.keyboardDidHide()
        keyboardStopped()
        keyboardDidChange()
    }

    @objc private func keyboardDidShow(_ note: Notification) {
        // A back swipe carries the page and its keyboard away: the dock and the key row stay as they are.
        guard !keyboardDock.isHoldingForPop else { return }
        // A show a newer hide interrupted (the keyboard key pressed twice).
        guard !isStale(note), !endsOnScreen(note, onScreen: false) else { return }
        keyboardStopped()
        keyboardDidChange()
    }

    /// The tracker forgot a keyboard nothing owns (UIKit never posted its
    /// hide): the dock's guide is already back at rest; the key row's
    /// keyboard glyph, a TUI's rows and the saved frame follow as after a hide.
    private func keyboardDropped() {
        dock.keyboardWillHide()
        dock.keyboardDidHide()
        if model.keyboardVisible { model.keyboardVisible = false }
        // As keyboardDidHide: output held while the keyboard moved goes out.
        keyboardStopped()
        keyboardDidChange()
    }

    /// A did-show or did-hide that ends a transition a later one replaced
    /// (`MobileKeyboardFrameTracker.isStale(didChangeTo:)`).
    private func isStale(_ note: Notification) -> Bool {
        guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return false }
        return keyboardTracker.isStale(didChangeTo: end)
    }

    /// A did-show whose end frame is off screen (or a did-hide whose end frame
    /// is on screen) belongs to a transition being reversed. A hide that lands
    /// just after a show's animation, but before UIKit posted its did-show,
    /// gets that did-show with the hide's frame, ahead of the hide's will
    /// (measured: did-show 24 ms past the show's duration, so `isStale` lets it
    /// through). Laying out on it put the composer at the bottom in one frame
    /// while the keyboard was still up; the will that follows moves it inside
    /// the keyboard's animation instead.
    private func endsOnScreen(_ note: Notification, onScreen: Bool) -> Bool {
        guard let notified = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return false }
        let frame = keyboardDock.keyboardFrame(notified: notified)
        return (visibleKeyboardHeight(frame) > 0.5) == onScreen
    }

    /// A floating keyboard counts as visible where it overlaps the terminal. The dock
    /// independently reserves space only for a keyboard covering the bottom edge.
    private func visibleKeyboardHeight(_ frame: CGRect) -> CGFloat {
        if traitCollection.userInterfaceIdiom == .pad, let window = view.window {
            return TerminalDockVisibility.overlap(keyboard: window.convert(frame, from: nil),
                                                  viewport: view.convert(view.bounds, to: window))
        }
        return TerminalDockVisibility.overlap(keyboard: frame, viewport: view.window?.screen.bounds ?? UIScreen.main.bounds)
    }

    /// The keyboard starts to move (will-show, will-hide). Its movement is
    /// tracked for the replay hold (`TerminalKeyboardReplayHold`): a redraw
    /// the Mac sends at fewer rows for another cause (a chrome change) while
    /// the keyboard moves waits for it to stop. The layout pass the keyboard
    /// starts measures a full-screen app's new rows; they go to the Mac once
    /// they settle (`TerminalResizeSettle`).
    private func keyboardWillMove(_ note: Notification) {
        let duration = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0
        keyboardMovement &+= 1
        // A redraw the last move waited for and never got is not timed.
        redrawWaitStarted = nil
        if duration > 0 {
            replayHold.keyboardStarted()
            keyboardMoveEnds = CACurrentMediaTime() + duration
            let movement = keyboardMovement
            // A did-show or did-hide that never comes (a reversed transition)
            // ends the movement after its own duration.
            DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.1) { [weak self] in
                guard let self, self.keyboardMovement == movement else { return }
                self.keyboardStopped()
            }
        } else {
            // No animation (a hardware keyboard, an input view reload): the
            // keyboard is at its end already.
            keyboardStopped()
        }
    }

    /// The keyboard reached its end (or a reversal ended its movement): output
    /// held back while it moved (`replayHold`) goes to the screen.
    private func keyboardStopped() {
        // A full-screen app whose rows the move changed: its own redraw at
        // them is still to come (the resize's settle, the round trip, the
        // replay). Timed from here to the replay on screen (`swapArea`).
        // Compared with the rows when the keyboard last stopped: the layout
        // pass that changes them can run before will-show/will-hide.
        let before = rowsAtLastStop
        rowsAtLastStop = tuiRows
        if model.isTUI, let before, before != tuiRows, redrawWaitStarted == nil {
            if resizeSettle.pending != nil || (appliedHostRows ?? model.session.remoteRows).map({ $0 != tuiRows }) == true {
                redrawWaitStarted = CACurrentMediaTime()
            } else {
                // Redrawn while the keyboard still moved.
                model.keyboardRedrawMs.append(0)
            }
        }
        apply(replayHold.keyboardStopped())
    }

    /// The page's rows when the keyboard last stopped.
    private var rowsAtLastStop: Int?
    /// When the keyboard stopped with a full-screen app's redraw still to come.
    private var redrawWaitStarted: CFTimeInterval?

    /// A keyboard hold ended (`TerminalKeyboardReplayHold.Release`): a reset
    /// behind the held grid gets its held frame now, before its replay is
    /// fed, and the output queue goes on.
    private func apply(_ release: TerminalKeyboardReplayHold.Release, pageWide: Bool = false) {
        if release.takeHeldFrame { freezeLastFrame(pageWide: pageWide) }
        guard release.resume else { return }
        sizingLog.notice("keyboard hold ended: the Mac's redraw at \(self.tuiRows, privacy: .public) rows goes to the screen")
        scheduleOutput()
    }

    @objc private func keyboardDidChange() {
        measured("keyboard-did") { keyboardSettledLayout() }
    }

    /// The keyboard settled. A full-screen app's rows follow the stack
    /// (`TerminalGridSizing`); a shell keeps its rows.
    private func keyboardSettledLayout() {
        view.setNeedsLayout()
        view.layoutIfNeeded()
        // The page changed without output (the keyboard came or went): the
        // saved frame for the next cold launch follows (R2-5).
        model.saveFrameSoon()
        updateViewport(visibleMinY: scrollView.contentOffset.y)
    }

    /// Keyboard state for the toolbar icon and the input target; layout
    /// follows the keyboard layout guide on its own.
    private func setKeyBar(visible: Bool, note: Notification) {
        guard model.keyboardVisible != visible else { return }
        model.keyboardVisible = visible
    }
}

#if DEBUG
/// DEBUG (`-cmux-dock-probe`): one accessibility element in the window whose value is every
/// terminal page's dock as laid out now (`TerminalViewController.dockProbeLine`), the pages off
/// screen and out of accessibility too, read by UI tests (TerminalTabDockUITests).
final class TerminalDockProbe: UIView {
    static let enabled = CommandLine.arguments.contains("-cmux-dock-probe")
    private static let pages = NSHashTable<TerminalViewController>.weakObjects()

    static func register(_ page: TerminalViewController) {
        if enabled { pages.add(page) }
    }

    static func install(in window: UIWindow?) {
        guard enabled, let window, !window.subviews.contains(where: { $0 is TerminalDockProbe }) else { return }
        let probe = TerminalDockProbe(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        probe.isAccessibilityElement = true
        probe.accessibilityIdentifier = "terminal.dock.probe"
        probe.accessibilityLabel = "Dock probe"
        probe.accessibilityTraits = .staticText
        probe.isUserInteractionEnabled = false
        window.addSubview(probe)
    }

    override var accessibilityValue: String? {
        get { Self.pages.allObjects.map(\.dockProbeLine).joined(separator: " || ") }
        set {}
    }
}

/// DEBUG: how long a terminal page's leave held the main thread for its card
/// (`viewWillDisappear`), appended as `{"t":SECONDS,"leave_ms":MS}` to `CMUX_MOBILE_PING_LOG`
/// when set (TerminalLeaveHangUITests reads it beside the main-queue pings).
enum TerminalLeaveTiming {
    private static let path = ProcessInfo.processInfo.environment["CMUX_MOBILE_PING_LOG"]

    static func note(ms: Double) {
        guard let path else { return }
        let line = String(format: "{\"t\":%.3f,\"leave_ms\":%.1f}\n", Date().timeIntervalSince1970, ms)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data(line.utf8))
        }
    }
}
#endif

/// The row shift's state, owned by the surface's output queue: every
/// `filter` call runs there, in feed order.
/// A still of the page taken on the main thread (`TerminalViewController.capture`)
/// and composed here, on any thread: the terminal background, the presented
/// frame's rows clipped to the page's rows area, and the cursor's cell with
/// the cursor hidden and its glyph kept (`TerminalCursorErase`). No chrome
/// (`TerminalStillPlan`).
struct TerminalPageCapture: @unchecked Sendable {
    let bounds: CGRect
    let scale: CGFloat
    var surface: TerminalPresentedCopy?
    /// The rows rendered on the main thread when the copy failed.
    var fallback: CGImage?
    let surfaceClip: CGRect
    var surfaceFrame: CGRect
    let cursor: CGRect?
    /// The terminal's background (its Mac's terminal theme, `TerminalViewController.terminalBackground`).
    let background: UIColor

    func render() -> UIImage? {
        let width = Int((bounds.width * scale).rounded()), height = Int((bounds.height * scale).rounded())
        guard width > 0, height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { return nil }
        // UIKit's coordinates (top-left origin, points): memory row 0 is the top.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: scale, y: -scale)
        UIGraphicsPushContext(context)
        background.setFill()
        UIRectFill(bounds)
        if let image = surface?.makeImage() ?? fallback, !surfaceFrame.isNull, !surfaceClip.isEmpty {
            context.saveGState()
            context.clip(to: surfaceClip)
            UIImage(cgImage: image).draw(in: surfaceFrame)
            context.restoreGState()
        }
        UIGraphicsPopContext()
        if let cursor, let data = context.data {
            let pixels = CGRect(x: cursor.minX * scale, y: cursor.minY * scale, width: cursor.width * scale, height: cursor.height * scale)
                .intersection(surfaceClip.applying(CGAffineTransform(scaleX: scale, y: scale)))
                .integral.intersection(CGRect(x: 0, y: 0, width: width, height: height))
            if !pixels.isNull, !pixels.isEmpty {
                var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
                background.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
                TerminalCursorErase.erase(pixels: data.assumingMemoryBound(to: UInt8.self), bytesPerRow: context.bytesPerRow,
                                          rect: .init(x: Int(pixels.minX), y: Int(pixels.minY), width: Int(pixels.width), height: Int(pixels.height)),
                                          background: (UInt8(max(0, min(255, red * 255)).rounded()), UInt8(max(0, min(255, green * 255)).rounded()),
                                                       UInt8(max(0, min(255, blue * 255)).rounded())),
                                          bounds: (width, height))
            }
        }
        guard let image = context.makeImage() else { return nil }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }
}

final class RowShiftBox: @unchecked Sendable {
    private var shift = TerminalRowShift()

    func filter(_ data: Data, offset: Int, remoteRows: Int) -> Data {
        shift.filter(data, offset: offset, remoteRows: remoteRows)
    }
}

/// The output pump's work since the screen was made (`outputCounts`).
struct TerminalOutputPumpCounts: Equatable {
    /// Display frames the output link ran on.
    var frameTicks = 0
    /// Calls into the pump (frames, burst wakes, arrivals).
    var pumps = 0
    /// Batches handed to Ghostty.
    var batches = 0
}

/// A display link target that does not retain the controller. Once its
/// owner is gone the link stops itself (round 11 A3: a controller freed
/// while its follow fallback waited left that link firing forever).
@MainActor
final class DisplayLinkProxy: NSObject {
    private weak var owner: AnyObject?
    private let action: @MainActor () -> Void

    init(owner: AnyObject, _ action: @escaping @MainActor () -> Void) {
        self.owner = owner
        self.action = action
    }

    @objc func step(_ link: CADisplayLink) {
        guard owner != nil else { return link.invalidate() }
        action()
    }
}

/// A view whose layer is a gradient.
final class GradientView: UIView {
    override class var layerClass: AnyClass { CAGradientLayer.self }
    var gradient: CAGradientLayer { layer as! CAGradientLayer }
}

/// Where the Mac's grid note goes (`TerminalViewController.applyHostGridNote`).
enum HostGridNoteSpot: Equatable {
    case none
    /// Below a shorter grid: `gridHeight` points under its first row, then `offset`.
    case letterbox(gridHeight: CGFloat, offset: CGFloat)
    /// The compact chip of this size in the terminal area's top-trailing corner.
    case corner(CGSize)
}

/// Who owns the chrome around the terminal (see `TerminalViewController`).
public enum TerminalChrome: Sendable {
    /// `TerminalScreen` in a navigation stack: its own toolbar and the safe area.
    case standalone
    /// A workspace tab: CmuxTabsKit's status bar area and floating toolbar.
    case embedded
}

// MARK: The Mac's grid when it is not the phone's

/// PROTOCOL.md "Terminal sizing policy", "A grid larger than the phone":
/// the mirror takes the Mac's columns (never rewrapped at the phone's width),
/// the page pans sideways when it is wider, and a full-screen app is pinned
/// to the top and letterboxed (or shifted to keep its cursor row) when its
/// rows differ. The phone's claim stays its own grid (`measuredGrid`).
extension TerminalViewController: @MainActor UIGestureRecognizerDelegate {
    var hostLayout: TerminalHostGridLayout {
        let remoteColumns = appliedHostColumns ?? model.session.remoteColumns
        return TerminalHostGridLayout(viewportWidth: TerminalHostGridLayout.viewportWidth(
                                          pageWidth: view.bounds.width, leftInset: embeddedInsets.left,
                                          rightInset: embeddedInsets.right, sidePadding: Self.sidePadding), cell: cell,
                                      scale: view.window?.screen.scale ?? surface.renderScale, hostColumns: remoteColumns,
                                      hostRows: remoteColumns == nil ? nil : appliedHostRows ?? model.session.remoteRows,
                                      visibleRows: tuiGridHold.rows(page: tuiRows))
    }

    /// The page's width between its side insets: the scroll view's.
    var bandWidth: CGFloat {
        max(0, view.bounds.width - embeddedInsets.left - embeddedInsets.right)
    }

    /// The page's scrollable width: the mirror plus its side padding.
    var contentWidth: CGFloat {
        max(bandWidth, hostLayout.surfaceWidth + 2 * Self.sidePadding)
    }

    func applyContentWidth() {
        let width = contentWidth
        if scrollView.contentSize.width != width {
            scrollView.contentSize.width = width
        }
        let maxX = max(0, width - bandWidth)
        if scrollView.contentOffset.x > maxX || scrollView.contentOffset.x < 0 {
            scrollView.contentOffset.x = min(max(0, scrollView.contentOffset.x), maxX)
        }
        scrollView.isDirectionalLockEnabled = true
        scrollView.showsHorizontalScrollIndicator = maxX > 0
    }

    /// Before a batch is fed: the Mac's columns changed (`vt-state`,
    /// `resized`), so the mirror takes them now, ahead of the bytes drawn
    /// for them (its replay follows a reset).
    // Runs before every output batch.
    // perf-hot: 0.05ms
    func syncHostGrid() {
        guard cell.width > 0, view.bounds.width > 0 else { return }
        let layout = hostLayout
        // The columns (the mirror's width) or only the rows (the letterbox,
        // the primary screen's pin, the note) changed.
        if layout.surfaceWidth != mirrorWidth || layout.hostRows != laidOutHostRows {
            sizingLog.notice("mirror follows the Mac: \(layout.columns, privacy: .public) columns, \(layout.hostRows ?? -1, privacy: .public) rows (phone \(layout.phoneColumns, privacy: .public), capped \(layout.isCapped, privacy: .public))")
            view.setNeedsLayout()
            view.layoutIfNeeded()
        }
    }

    /// Typing pans just far enough to show the cursor's column.
    func followCursorColumn() {
        let layout = hostLayout
        guard layout.maxPanX > 0, cell.width > 0, let cursor = surface.visibleCursorCell else { return }
        let column = Int(floor((cursor.minX - surface.gridPadding.x) / cell.width))
        if model.isTUI {
            let pan = layout.pan(toShowColumn: column, from: tuiPanX)
            if pan != tuiPanX { tuiPanX = pan; applyTUIPlacement() }
        } else {
            let pan = layout.pan(toShowColumn: column, from: scrollView.contentOffset.x)
            if pan != scrollView.contentOffset.x { scrollView.contentOffset.x = pan }
        }
    }

    /// The full-screen app's surface in its host: panned, shifted to keep
    /// the cursor row, and the letterbox note under a shorter grid.
    func applyTUIPlacement() {
        guard model.isTUI, surface.superview === tuiHost, cell.height > 0 else {
            if tuiKeyboardLift != 0 {
                tuiKeyboardLift = 0
                tuiClip.bounds.origin.y = 0
            }
            return
        }
        let layout = hostLayout
        tuiPanX = layout.clampPan(tuiPanX)
        tuiRowShift = layout.rowShift(keeping: surface.cursorViewportRow, from: tuiRowShift)
        let origin = CGPoint(x: -tuiPanX, y: -CGFloat(tuiRowShift) * cell.height)
        if surface.frame.origin != origin {
            UIView.performWithoutAnimation { surface.frame.origin = origin }
        }
        // A grid taller than the area (the keyboard came up, the app's
        // redraw at the new rows is on its way): its bottom rides the stack
        // and its top is clipped; it moves down only as far as the cursor's
        // row needs, in whole rows. One contiguous slice of the real grid.
        // Set in the layout pass, so inside the keyboard's own animation.
        let lift = TerminalGridSizing(cellHeight: cell.height)
            .keyboardLift(gridRows: tuiGridHold.rows(page: tuiRows), visibleHeight: tuiClip.bounds.height,
                          cursorRow: surface.cursorViewportRow.map { $0 - tuiRowShift })
        if lift != tuiKeyboardLift {
            tuiKeyboardLift = lift
            tuiClip.bounds.origin.y = -lift
        }
        positionHostGridNote()
        if finder.isActive { finder.redraw() }
    }

    /// The Mac's grid is the phone's own, as sent or still on its way.
    var hostGridIsPhonesOwn: Bool {
        guard let columns = appliedHostColumns ?? model.session.remoteColumns, let rows = feedHostRows else { return true }
        let grid = TerminalResizeSettle.Size(columns: columns, rows: rows)
        // The grid before the last send is the phone's only while no other
        // device is named as its owner: a named owner's grid that happens to
        // equal the phone's old claim is that device's, not a resize in flight.
        return grid == sentGrid || (hostGridOwner == nil && grid == sentGridBefore)
    }

    /// The primary screen shows the Mac's shorter grid whole at the top: it
    /// has a letterbox, is not the phone's own, and fits above the dock now.
    /// With the keyboard up and less room than the grid, the page follows
    /// the cursor row instead, as without a letterbox
    /// (docs/shared-terminal-sizing.md: it slides up only as far as the cursor needs).
    var pinsHostGrid: Bool {
        guard let box = hostLayout.letterbox, !hostGridIsPhonesOwn else { return false }
        return box.top <= bottomStack.frame.minY - chromeTop + 0.5
    }

    /// The note's text and spot for the Mac's grid and owner now. Runs when
    /// they or the page's layout change, never per frame (it builds text).
    func applyHostGridNote() {
        let layout = hostLayout
        guard cell.height > 0, !hostGridIsPhonesOwn, let note = layout.note(owner: hostGridOwner) else {
            hostGridNoteSpot = .none
            positionHostGridNote()
            return
        }
        let corner = layout.letterbox == nil
        let text = corner ? layout.compactNote ?? note : note
        if hostGridNote.text != text { hostGridNote.text = text }
        if hostGridNote.accessibilityLabel != note { hostGridNote.accessibilityLabel = note }
        // The corner chip sits over the grid's rows: an opaque pill of the
        // terminal background, so the text under it never shows through.
        hostGridNote.textAlignment = corner ? .center : .natural
        // Opaque (visual review of #42422): the rows scroll under it, so it cannot keep to one row;
        // nothing of the text under it may show through, and a hairline marks its edge.
        hostGridNote.backgroundColor = corner ? CmuxMobileGhosttyApp.background : .clear
        hostGridNote.layer.cornerRadius = corner ? 6 : 0
        hostGridNote.layer.borderWidth = corner ? 1 / max(1, traitCollection.displayScale) : 0
        hostGridNote.layer.borderColor = corner ? hostGridNote.textColor.withAlphaComponent(0.35).cgColor : nil
        hostGridNote.clipsToBounds = corner
        let line = ceil(hostGridNote.font.lineHeight)
        if let box = layout.letterbox {
            hostGridNoteSpot = .letterbox(gridHeight: box.top, offset: min(8, max(0, box.height - line) / 2))
        } else {
            let pointSize = hostGridNote.font.pointSize
            if hostGridChipSize?.text != text || hostGridChipSize?.pointSize != pointSize {
                let width = ceil(hostGridNote.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: line)).width)
                hostGridChipSize = (text, pointSize, CGSize(width: width + 12, height: line + 4))
            }
            hostGridNoteSpot = .corner(hostGridChipSize?.size ?? .zero)
        }
        positionHostGridNote()
    }

    /// Places the note from `hostGridNoteSpot`: below the grid's last row,
    /// over no text and above the dock (hidden where it does not fit, e.g.
    /// under the keyboard), or in the terminal area's top-trailing corner.
    /// O(1) and builds nothing: it runs on every scroll frame.
    func positionHostGridNote() {
        let line = ceil(hostGridNote.font.lineHeight)
        let areaTop = model.isTUI ? tuiClip.frame.minY : chromeTop
        let areaBottom = model.isTUI ? min(tuiClip.frame.maxY, bottomStack.frame.minY) : bottomStack.frame.minY
        var frame = CGRect.zero
        switch hostGridNoteSpot {
        case .none:
            break
        case .corner(let size):
            frame = CGRect(x: view.bounds.width - embeddedInsets.right - Self.sidePadding - size.width, y: areaTop + 4,
                           width: size.width, height: size.height)
        case .letterbox(let gridHeight, let offset):
            let gridBottom: CGFloat?
            if model.isTUI {
                // The host's top from its constraints (bottom on the clip's
                // bottom, `tuiHeight` tall), not its frame: in the page's
                // layout pass (`layoutTerminal`) the clip is laid out but the
                // host inside it is not yet, so its frame still has the old
                // rows (a page or chrome change sets them) and the note was
                // hidden above the terminal area, never placed again.
                gridBottom = surface.superview === tuiHost
                    // The clip's height, not its bounds' maxY: the keyboard
                    // lift moves the bounds origin, and the host with it.
                    ? tuiClip.convert(CGPoint(x: 0, y: tuiClip.bounds.height - tuiHeight.constant + gridHeight), to: view).y : nil
            } else if let document, cell.height > 0, scrollbar.total > 0 {
                // The Mac's screen is the mirror's last rows: its bottom is
                // the scrollback's end, wherever the document was last measured.
                gridBottom = scrollView.frame.minY + document.contentY(ofRow: scrollbar.total, cellHeight: cell.height) - scrollView.contentOffset.y - topBounceLift
            } else {
                gridBottom = nil
            }
            if let gridBottom {
                frame = CGRect(x: embeddedInsets.left + Self.sidePadding, y: gridBottom + offset,
                               width: bandWidth - 2 * Self.sidePadding, height: line)
            }
        }
        let shown = !frame.isEmpty && frame.minY >= areaTop - 0.5 && frame.maxY <= areaBottom + 0.5
        if hostGridNote.isHidden == shown { hostGridNote.isHidden = !shown }
        if shown, hostGridNote.frame != frame {
            UIView.performWithoutAnimation { hostGridNote.frame = frame }
        }
    }

    @objc func tuiPanned(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .began:
            tuiPanStartX = tuiPanX
            fallthrough
        case .changed, .ended:
            tuiPanX = hostLayout.clampPan(tuiPanStartX - pan.translation(in: tuiClip).x)
            applyTUIPlacement()
            #if DEBUG
            EdgeSwipeProbe.set("tuiPanX", "\(Int(tuiPanX.rounded()))")
            #endif
        default:
            break
        }
    }

    /// A tap on the shell notes whether it landed on a moving scroll (that tap only stops it).
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === shellTap {
            tapStoppedScroll = fling != nil || glide != nil || scrollView.isDecelerating
        }
        return true
    }

    /// The sideways pan of a full-screen app wider than the phone: a drag
    /// that is more horizontal than vertical (the app's own drag scrolls it).
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === tuiHorizontalPan, let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        guard model.isTUI, hostLayout.maxPanX > 0 else { return false }
        let moved = pan.translation(in: pan.view)
        let motion = moved == .zero ? pan.velocity(in: pan.view) : moved
        return abs(motion.x) > abs(motion.y)
    }
}

final class TerminalScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool { true }

    /// The offset is being set by the screen itself, not by UIKit's pan or deceleration.
    var setsOwnOffset: () -> Bool = { false }
    /// What UIKit's gesture did with the last move (`moveContent(by:)`), for the probe.
    private(set) var gestureKeptMove: Bool?
    var onJudged: ((Bool) -> Void)?

    private enum Gesture { case none, pan, deceleration }
    private var gesture: Gesture {
        isTracking || isDragging ? .pan : isDecelerating ? .deceleration : .none
    }
    /// A move made under a gesture that works out each offset from where it began: every
    /// offset it sets is the move short, until the gesture ends.
    private var carried: (move: CGFloat, gesture: Gesture, judged: Bool)?
    /// The last offset UIKit's gesture asked for, before anything carried was added.
    private var lastAsked: CGFloat?
    private var moving = false
    /// What each kind of gesture did with a move the last time one was judged.
    private static var keeps: [Gesture: Bool] = [:]

    /// A finger took the page: a move carried under the last gesture ended with it (a pan that
    /// lifted with no deceleration sets no offset after it, so nothing else clears it).
    func gestureBegan() {
        carried = nil
        lastAsked = nil
    }

    /// The content moved down by `distance` under the page (rows were added above the ones on
    /// screen, the document's top moved): the offset moves with it, so no row moves on screen.
    /// A finger or a deceleration keeps going from the new offset. UIKit works a pan's offsets
    /// out from where the pan began on some systems and from the current offset on others;
    /// the first offset it sets after the move says which, and from then on each offset it
    /// sets gets the move added, or not.
    func moveContent(by distance: CGFloat) {
        guard abs(distance) > 0.01 else { return }
        let gesture = gesture
        moving = true
        contentOffset.y += distance
        moving = false
        gestureKeptMove = nil
        guard gesture != .none else {
            carried = nil
            return
        }
        // Added to what an earlier move still carries.
        carried = ((carried?.gesture == gesture ? carried?.move ?? 0 : 0) + distance, gesture, false)
    }

    override var bounds: CGRect {
        get { super.bounds }
        set {
            guard !moving, newValue.origin.y != super.bounds.origin.y, !setsOwnOffset() else {
                super.bounds = newValue
                return
            }
            var value = newValue
            let asked = newValue.origin.y
            if var carry = carried {
                if carry.gesture != gesture {
                    // Another gesture (a lift into a deceleration): it starts from the offset as it is.
                    carried = nil
                } else {
                    if !carry.judged {
                        carry.judged = true
                        // From where it was before the move (its own last offset), or from the offset now?
                        let fromBefore = abs(asked - (lastAsked ?? asked))
                        let fromNow = abs(asked - super.bounds.origin.y)
                        let keeps = abs(carry.move) < 240 ? (Self.keeps[carry.gesture] ?? true) : fromNow <= fromBefore
                        if abs(carry.move) >= 240 { Self.keeps[carry.gesture] = keeps }
                        gestureKeptMove = keeps
                        onJudged?(keeps)
                        if keeps { carry.move = 0 }
                    }
                    carried = carry.move == 0 ? nil : carry
                    value.origin.y += carry.move
                }
            }
            lastAsked = asked
            super.bounds = value
        }
    }
}

/// Decelerates like UIScrollView (rate 0.998 per millisecond) on the display link.
@MainActor
final class FlingAnimator {
    private weak var scrollView: UIScrollView?
    private var velocity: CGFloat
    private let minY: CGFloat
    private var maxY: CGFloat
    private var link: CADisplayLink?

    /// The content grew above the rows on screen: the fling's end moved with it.
    func contentMoved(maxY: CGFloat) { self.maxY = maxY }
    private var last: CFTimeInterval = 0
    var onEnd: (() -> Void)?

    init(scrollView: UIScrollView, velocity: CGFloat, minY: CGFloat, maxY: CGFloat) {
        self.scrollView = scrollView
        self.velocity = velocity
        self.minY = minY
        self.maxY = maxY
    }

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.preferredFrameRateRange = .terminal
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
        onEnd?()
    }

    /// DEBUG pacing: display frames seen, frames that came later than 1.5
    /// display intervals (a hitch), the longest interval, and the main-thread
    /// time spent per step.
    static var pacing = (frames: 0, hitches: 0, longestMs: 0.0, stepMs: 0.0)
    private var previousTimestamp: CFTimeInterval = 0

    @objc private func step(_ link: CADisplayLink) {
        let began = CACurrentMediaTime()
        defer { Self.pacing.stepMs = max(Self.pacing.stepMs, (CACurrentMediaTime() - began) * 1000) }
        if previousTimestamp > 0 {
            let interval = link.timestamp - previousTimestamp
            let expected = link.targetTimestamp - link.timestamp
            Self.pacing.frames += 1
            Self.pacing.longestMs = max(Self.pacing.longestMs, interval * 1000)
            if expected > 0, interval > expected * 1.5 { Self.pacing.hitches += 1 }
        }
        previousTimestamp = link.timestamp
        guard let scrollView else { return stop() }
        // A finger down stops it, as it stops UIKit's own deceleration.
        if scrollView.isTracking { return stop() }
        if last == 0 { last = link.timestamp; return }
        let dt = link.targetTimestamp - last
        last = link.targetTimestamp
        velocity *= pow(0.998, dt * 1000)
        var y = scrollView.contentOffset.y + velocity * dt
        if y <= minY || y >= maxY {
            y = min(max(y, minY), maxY)
            velocity = 0
        }
        scrollView.contentOffset.y = y
        if abs(velocity) < 8 { stop() }
    }
}

/// What the DEBUG scroll indicator probe measures the thumb against: the toolbar's bottom edge and
/// the composer stack's top edge as drawn (`ScrollIndicatorEdges`).
extension TerminalViewController: ScrollIndicatorEdgesSource {
    var indicatorScrollView: UIScrollView? { scrollView }

    func indicatorEdges(in window: UIWindow) -> (chromeBottom: CGFloat, composerTop: CGFloat)? {
        guard view.window === window, bottomStack.window === window, !bottomStack.isHidden else { return nil }
        let probe = MobileKeyboardProbe()
        return (probe.onScreen(view, in: window).minY + chromeTop, probe.onScreen(bottomStack, in: window).minY)
    }
}
#endif
