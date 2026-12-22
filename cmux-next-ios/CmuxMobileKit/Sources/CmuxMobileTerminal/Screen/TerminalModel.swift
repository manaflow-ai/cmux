#if os(iOS)
import CmuxMobileArtifacts
import CmuxMobileLinkFFI
public import CmuxMobileRealtime
public import CmuxMobileDesign
import CmuxMobileTransport
import Foundation
import Observation
import OSLog
import UIKit

private let modelLog = Logger(subsystem: "dev.cmux.mobile", category: "terminal")

/// The terminal screen's state, shared by the UIKit controller (surface,
/// scrolling, keyboard tracking) and the SwiftUI chrome (toolbar, composer,
/// key bar, sheets). The session is the data source.
@MainActor
@Observable
public final class TerminalModel {
    /// Recovery supplied by the shell: retries the owning Mac and its attach.
    public var reconnect: (@MainActor () async -> Void)?
    public let session: any TerminalSession
    public let artifactSource: any ArtifactSource

    public internal(set) var title: String
    public internal(set) var programName: String
    /// The Mac the session runs on (`Workspace.macID`): the terminal shows that Mac's terminal
    /// theme (``CmuxMobileTerminalThemes``). Nil for a placeholder or mock session.
    public var hostMacID: String?
    /// The terminal theme the surface shows now (its card paints the same background); nil until
    /// a Mac ever sent one.
    public internal(set) var hostTheme: CmuxMobileTerminalTheme?
    /// The page's background: the theme it shows, else its Mac's known theme, else the phone's
    /// terminal default. The card and the top bar's band paint it too.
    public var pageBackground: UIColor { Self.pageBackground(macID: hostMacID, shown: hostTheme) }

    /// The page's text colour, by the same rule: the loading mark's (``TerminalLoadingMark``).
    public var pageForeground: UIColor {
        (hostTheme ?? CmuxMobileTerminalThemes.shared.theme(for: hostMacID))?.foregroundColor ?? CmuxMobileGhosttyApp.foreground
    }

    /// A terminal of `macID`'s page background, with no model (a tab not opened yet).
    public static func pageBackground(macID: String?, shown: CmuxMobileTerminalTheme? = nil) -> UIColor {
        (shown ?? CmuxMobileTerminalThemes.shared.theme(for: macID))?.backgroundColor ?? CmuxMobileGhosttyApp.background
    }
    /// Alternate screen: the program owns scrolling; the frame pins to the composer.
    public internal(set) var isTUI = false
    public internal(set) var keyboardVisible = false
    /// The terminal surface is first responder: keys go to the PTY as typed.
    public internal(set) var directTyping = false
    public internal(set) var isScrolledUp = false
    /// How many times the screen took the Jump to bottom row away. The row's view compares its state
    /// between two of its passes, and a hide and a show in one step were no change to it: the screen
    /// had taken the row away, and nothing put it back while the page was away from the prompt.
    var jumpRowHides = 0
    /// Whether the screen shows the Mac's terminal; anything else draws the
    /// connecting placeholder over it.
    public internal(set) var connectionState: TerminalConnectionState
    /// Says when a dropped connection with nothing to tap may show its line: the shared quiet bound
    /// (``QuietStatusGate/threshold``, 10 s).
    @ObservationIgnored public let quietStatus: QuietStatusGate
    /// Says when a dropped connection with Retry (``reconnect``) may show its line: the link's grace
    /// (``LinkNoticeGrace/delay``, 3.5 s), as the Workspaces toast does (Aziz, 2026-12-04: the top
    /// toast "only after a grace period of about 3–4 s").
    @ObservationIgnored public let linkGrace: QuietStatusGate
    /// The one quiet status line, in the page's top toast (``pageNotice``): nil while attached and
    /// until the outage has lasted its gate (``linkGrace`` with Retry, which its host always gives
    /// it; else ``quietStatus``: a state the person can do nothing about waits the shared bound).
    /// The page keeps showing its last frame meanwhile. Retry sits beside it (``reconnect``).
    public var connectionLine: String? {
        if processExited { return Self.processExitedLine }
        if closedOnMac { return Self.closedOnMacLine }
        // Disconnected on purpose: said at once (nothing is coming back by itself), with Retry.
        if case .disconnected(let line) = connectionState { return line }
        return (reconnect == nil ? quietStatus : linkGrace).isShown ? connectionState.quietLine : nil
    }
    /// The Mac's live list says this terminal's shell ended: the line says so at once, in the
    /// Mac's words (its status line, `terminal.link.exited`), and nothing covers the screen.
    public var shellEnded = false
    /// The terminal's process exited: the Mac's list says so (``shellEnded``, set by the host from
    /// it), or the session heard it from the Mac first (``TerminalSessionEvent/exited(code:)``).
    public var processExited: Bool { shellEnded || sessionExited }
    /// The session says the terminal's process exited. Its own flag: the host sets ``shellEnded``
    /// from the Mac's list, which may not have caught up yet.
    public internal(set) var sessionExited = false
    /// The session says the Mac no longer has this terminal (``TerminalSessionEvent/closedOnMac``).
    public internal(set) var closedOnMac = false
    /// The top toast's line for ``closedOnMac``.
    public static let closedOnMacLine = "This terminal is no longer open on the Mac"
    /// The Mac's Restart Shell Here beside that line (nil: this phone cannot edit tabs).
    /// Not observed: it changes with ``shellEnded``, which redraws the line.
    @ObservationIgnored public var restartShell: (@MainActor () async -> Void)?
    /// The Mac's status line for a shell that ended (`terminal.link.exited`).
    public static let processExitedLine = "Process exited"
    /// The Mac's restart button title (`terminal.restart.button`).
    public static let restartShellTitle = "Restart Shell Here"
    var sticky = TerminalStickyModifiers()

    // Composer
    public var composerText = "" {
        didSet { if composerText != oldValue { onDraftChange?() } }
    }
    /// Told when the draft to keep changes (``draftToKeep``): the shell writes it to disk.
    @ObservationIgnored public var onDraftChange: (@MainActor () -> Void)?
    /// Voice mode on this terminal's agent (set by the shell); the composer's
    /// voice button shows only when there is one.
    public var voiceSource: (any AgentVoiceSource)?
    var composerFocused = false
    /// Incremented to ask the composer field to take focus.
    var composerFocusRequest = 0
    /// Focus asked for before the composer was on screen (a new tab).
    var composerFocusOnAppear = false
    public internal(set) var attachments: [ComposerAttachment] = []
    var showPhotoPicker = false {
        didSet { updateCovered() }
    }
    var showFileImporter = false {
        didSet { updateCovered() }
    }
    /// The composer's camera, full screen over the page.
    var showCamera = false {
        didSet { updateCovered() }
    }
    /// Sends one attachment to the Mac and returns its path there (the
    /// link's `upload` service), reporting the bytes the link took. Nil until the page has a Mac
    /// to send to: an attachment added then fails at once, and goes when this is set.
    public var uploader: AttachmentUploads.Uploader? {
        didSet {
            uploads.uploader = uploader
            if uploader != nil { retryUploadsWaitingForAMac() }
        }
    }
    /// The composer's attachments' uploads, started as each is added (ChatGPT's composer): each
    /// chip draws its own, and Send waits until every one is on the Mac.
    public let uploads = AttachmentUploads()
    /// The composer shows its `+` menu: on every terminal of a Mac, from the
    /// page's first frame, connected or not (the composer is whole in every
    /// state of the link; a `+` that came with the live session moved the
    /// field on every launch). Only the App Review demo's scripted shell,
    /// which has no Mac behind it, has none; the DEBUG mock stands in for a
    /// Mac so layout captures match live (SPEC M4).
    var attachmentsAvailable: Bool {
        #if DEBUG
        return true
        #else
        return !(session is MockTerminalSession)
        #endif
    }
    #if DEBUG
    /// Set by `demoConnection`: the link state a demo holds.
    @ObservationIgnored var demoHeldConnection: TerminalConnectionState?
    #endif
    /// The terminal surface is first responder (keys go straight to the PTY).
    var surfaceFocused = false
    /// The terminal or its composer has focus.
    var inputFocused: Bool { surfaceFocused || composerFocused || findFocused }
    /// The composer is shown (classic cmux iOS: open by default, closed with
    /// the compose key for this page's life).
    public internal(set) var composerPresented = true
    /// Hide Toolbar took the key row and the composer away until the next terminal tap.
    public internal(set) var chromeHidden = false
    /// Attachments are on their way to the Mac; Send waits for them.
    public var isUploading: Bool { uploads.isUploading }
    /// Some attachment is not on the Mac yet (on its way, failed or cancelled): Send waits.
    public var attachmentsBlockSend: Bool { !attachments.isEmpty && uploads.blocksSend }
    /// Why the last send with attachments failed (said in the page's top toast, ``pageNotice``).
    public internal(set) var attachmentError: String?
    /// The session reports its link state (``TerminalSessionEvent/connection(_:)``).
    @ObservationIgnored private var saysConnection = false
    /// The composer's text was not sent (the Mac is unreachable), or keys
    /// typed meanwhile were dropped: said in the page's top toast (``pageNotice``) until the
    /// person sends again or edits (termfix-r13 D5, T-INPUT-17).
    public internal(set) var composerNotice: String?

    // Artifacts
    public internal(set) var artifacts: [TerminalArtifact] = []
    public var showArtifacts = false {
        didSet {
            if showArtifacts, !oldValue { reconcileArtifactsWithScreen() }
            updateCovered()
        }
    }
    var artifactPath: [TerminalArtifact] = []
    /// Previews of HTML and Markdown show their source.
    var previewShowsSource = false
    /// Scans output for files and links off the main thread.
    @ObservationIgnored private var collector: TerminalArtifactCollector!
    private var reconcilePending = false

    let joystickEngine = JoystickEngine()

    /// Embedded (workspace tab): the page as last seen, for the tab grid card.
    public internal(set) var snapshot: UIImage?

    /// Where the rows drawn in `snapshot` end, as a fraction of its height (`TerminalFrameKeep.rowsEnd`):
    /// read once for each snapshot, when its card is first placed.
    var snapshotRowsEnd: CGFloat? {
        guard let snapshot else { return nil }
        if let known = snapshotRows, known.image === snapshot { return known.end }
        let end = TerminalFrameKeep.rowsEnd(snapshot)
        snapshotRows = (snapshot, end)
        return end
    }
    @ObservationIgnored private var snapshotRows: (image: UIImage, end: CGFloat?)?

    /// The Mac's screen as plain text (`read-screen`), fetched for the grid
    /// card of a tab not opened in this launch (D5), or of a started tab whose
    /// page is off screen while the grid shows (D6).
    public var cardScreenText: String? {
        didSet { cardScreenTextAt = CACurrentMediaTime() }
    }
    @ObservationIgnored private var cardScreenTextAt: CFTimeInterval = 0
    /// The Mac's screen still reads `cardScreenText`: date it now without a redraw.
    public func confirmCardScreenText() { cardScreenTextAt = CACurrentMediaTime() }
    /// When `snapshot` was last taken from the live page.
    @ObservationIgnored private var cardSnapshotAt: CFTimeInterval = 0

    /// The Mac's screen text arrived after the page's last snapshot.
    public var cardScreenTextIsNewer: Bool { cardScreenText != nil && cardScreenTextAt > cardSnapshotAt }

    /// The page drew output since its card snapshot (`TerminalCardLiveRefresh`).
    public var cardIsBehind: Bool { lastDrawnOutput > cardSnapshotAt }
    /// The card was taken in the last 0.3 s and the page drew nothing since (the grid's zoom took it
    /// as the page left): the page's leave takes no second one.
    var cardIsFresh: Bool { !cardIsBehind && CACurrentMediaTime() - cardSnapshotAt < 0.3 }

    /// The page is in a window, so its presented frame can be copied for the card.
    public var canCaptureCard: Bool { controller?.viewIfLoaded?.window != nil }

    /// The page was laid out and its session started in this launch.
    public var pageStarted: Bool { controller?.started == true }

    /// A tab rebuilt after it was cooled out of the warm set (a new, empty
    /// surface): its page as last seen, which the page shows dimmed under the
    /// connecting label until the Mac's terminal is attached again. Cleared on
    /// attach, so a later dropped link never covers the live surface with it.
    public private(set) var coldFrame: UIImage?

    public func restoreLastFrame(_ image: UIImage?) {
        guard let image else { return }
        coldFrame = image
        restoredFrame = image
        if snapshot == nil { snapshot = image }
    }

    /// A tab not opened in this launch lets go of the frame it was given: it was drawn at a
    /// font size or in a theme that is no longer the page's (`TerminalFrameStamp`).
    public func dropKeptFrame() {
        guard !pageStarted, let kept = restoredFrame else { return }
        if snapshot === kept { snapshot = nil }
        coldFrame = nil
        restoredFrame = nil
    }

    /// The cached frame this host was given (`restoreLastFrame`), kept after
    /// live output replaces `coldFrame`: what the tab keeps when its host
    /// goes before its page drew anything worth keeping.
    @ObservationIgnored private var restoredFrame: UIImage?

    /// The page drew the Mac's output while attached, since this host was
    /// built. Until then the surface holds nothing of the Mac's (a blank
    /// page, or one from before the first attach), and no frame from it may
    /// replace the tab's cached frame (`TerminalFrameKeep`).
    @ObservationIgnored public private(set) var drewLiveOutput = false

    /// Set by the controller.
    weak var controller: TerminalViewController?

    /// The page's session starts (its first layout): from here a link that is not up counts as
    /// down for the page's line (``connectionLine``). Before, the gates ran from the model's
    /// making, which for a terminal not opened in this launch is its grid card's: opened from the
    /// grid more than the grace later, its page said "Connecting to …" with Retry in the first
    /// frames of the zoom, before it had asked the Mac for anything (2026-12-15).
    func pageSessionStarts() {
        quietStatus.update(down: !connectionState.isAttached)
        linkGrace.update(down: !connectionState.isAttached)
    }

    // MARK: The card's text over the page (`TerminalCardTextHold`)

    /// The Mac's screen as text, as this terminal's grid card showed it, while the page made as
    /// that card opened stands in for its rows with it: the page's cover draws it where the grown
    /// card left it (`TerminalPageCover`) and the card goes on drawing it, whatever the link says.
    /// Nil once a frame with the Mac's rows is on screen, or after ``TerminalCardTextHold/cap``.
    public private(set) var heldCardText: String?
    /// The frame kept of the page, as this terminal's grid card showed it, held the same way: a
    /// card that showed a frame lands on a page that shows that frame until the Mac's rows are
    /// on screen, then dissolves into them.
    public private(set) var heldCardFrame: UIImage?
    /// This terminal's grid card showed its loading mark (it had no frame and no text), held the
    /// same way: the page shows the mark until the Mac's rows are on screen.
    public private(set) var heldCardMark = false
    /// The page width this terminal's card was last placed at (`TerminalTabCard.anchorOffset`).
    @ObservationIgnored var cardPageWidth: CGFloat?
    @ObservationIgnored private var cardTextHold = TerminalCardTextHold()
    @ObservationIgnored private var cardTextCap: Task<Void, Never>?
    @ObservationIgnored private var cardTextSettle: Task<Void, Never>?

    /// The page's controller is made. `openedFromGrid`: as its card opens from the tab grid.
    func pageMade(openedFromGrid: Bool) {
        let fits = TerminalCardFrameFit.shows(frameWidth: cardFramePageWidth, started: false,
                                              pageWidth: cardPageWidth ?? cardFramePageWidth ?? 0, screenText: cardScreenText)
        let card = TerminalCardContent.choose(sessionStarted: false, connecting: false, hasSnapshot: fits,
                                              screenText: cardScreenText, screenTextIsNewer: cardScreenTextIsNewer)
        guard cardTextHold.begin(openedFromGrid: openedFromGrid, card: card) else { return }
        switch card {
        case .savedFrame: heldCardFrame = snapshot
        case .placeholder: heldCardMark = true
        default: heldCardText = cardScreenText
        }
        guard heldCardFrame != nil || heldCardText != nil || heldCardMark else {
            _ = cardTextHold.take(.capPassed)
            return
        }
        cardTextSettle?.cancel()
        cardTextSettle = nil
        cardTextCap?.cancel()
        // A bounded wait on the clock, not a sync: a link that brings no rows gives the page back.
        cardTextCap = Task { [weak self] in
            do { try await ContinuousClock().sleep(for: .seconds(TerminalCardTextHold.cap)) } catch { return }
            self?.cardTextHoldTakes(.capPassed)
        }
    }

    /// The terminal put a frame on screen (every frame: nothing unless the text is held).
    func framePresented() {
        guard heldCardText != nil || heldCardFrame != nil || heldCardMark else { return }
        cardTextHoldTakes(.framePresented)
        // The first frame after the rows: the next one ends the hold, or a short bounded wait
        // on the clock when the screen draws no other (`TerminalCardTextHold.settle`).
        guard cardTextHold.awaitsNextFrame, cardTextSettle == nil else { return }
        cardTextSettle = Task { [weak self] in
            do { try await ContinuousClock().sleep(for: .seconds(TerminalCardTextHold.settle)) } catch { return }
            self?.cardTextHoldTakes(.settled)
        }
    }

    private func cardTextHoldTakes(_ event: TerminalCardTextHold.Event) {
        guard cardTextHold.take(event) else { return }
        cardTextCap?.cancel()
        cardTextCap = nil
        cardTextSettle?.cancel()
        cardTextSettle = nil
        heldCardText = nil
        heldCardFrame = nil
        heldCardMark = false
    }

    public init(session: any TerminalSession, artifactSource: any ArtifactSource, title: String = "zsh",
                quietStatus: QuietStatusGate = QuietStatusGate(),
                linkGrace: QuietStatusGate = QuietStatusGate(delay: LinkNoticeGrace.delay)) {
        self.quietStatus = quietStatus
        self.linkGrace = linkGrace
        self.session = session
        self.artifactSource = artifactSource
        self.title = title
        self.programName = session.programName
        self.connectionState = session.connectionState
        // The outage's gates wait for the page's session (`pageSessionStarts`): a model is made
        // for a grid card too, long before any page of it reaches for the Mac.
        joystickEngine.send = { [weak self] direction in self?.joystick(direction) }
        collector = TerminalArtifactCollector { [weak self] list in self?.artifacts = list }
        sizeClaimer = TerminalSizeClaimer(clock: ContinuousClock()) { [weak self] claims in
            self?.session.setClaimsSize(claims)
        }
    }

    // MARK: Size claim (PROTOCOL.md, "Terminal size claims")

    /// Tells the session when this phone's size should count on the Mac:
    /// only while the page is on screen, settled and taking input, the app is
    /// in the foreground and no sheet covers it.
    @ObservationIgnored private var sizeClaimer: TerminalSizeClaimer<ContinuousClock>!

    /// The page is on screen, settled and taking input (true), or not: off
    /// screen, behind another tab, zoomed out to the grid, mid-swipe.
    public func setPageShown(_ shown: Bool) {
        pageShown = shown
        sizeClaimer.set(pageShown: shown)
    }
    /// The page is on screen, settled and taking input (``setPageShown(_:)``).
    @ObservationIgnored public private(set) var pageShown = false

    /// The app is in the foreground (false: background, locked).
    public func setAppActive(_ active: Bool) {
        controller?.appActiveChanged(active)
        sizeClaimer.set(appActive: active)
    }

    /// The system's UI is over the app in the foreground (the app switcher,
    /// Control Center, Notification Center, a system alert, Face ID) or the
    /// app lock covers it: the person is not looking at the terminal.
    public func setAppObscured(_ obscured: Bool) {
        sizeClaimer.set(obscured: obscured)
    }

    /// A live page beside the active one (a warm neighbour of the horizontal
    /// tabs): one never shown gives up the claim a new session starts with
    /// at once, so a tab nobody opened never resizes the Mac's pane.
    public func setPageNeighbour(_ neighbour: Bool) {
        sizeClaimer.set(neighbour: neighbour)
    }

    /// Something of the workspace covers the settled page: the terminal's
    /// own chat face, or a sheet that takes the screen (the command palette,
    /// Screen Sharing, Move and Group).
    public func setCoveredByWorkspace(_ covered: Bool) {
        guard coveredByWorkspace != covered else { return }
        coveredByWorkspace = covered
        updateCovered()
    }
    @ObservationIgnored private var coveredByWorkspace = false

    /// Something covers the page: a sheet of its own (Files and Links, the
    /// photo picker, the file importer, the camera) or of its workspace.
    private func updateCovered() {
        sizeClaimer?.set(covered: showArtifacts || showPhotoPicker || showFileImporter || showCamera || coveredByWorkspace)
    }

    /// The Mac's output after an attach is drawn: a held last frame (a cold
    /// restore) goes now, not when the attach starts (that showed the stale
    /// frame over the live one, R2-5). Throttled, the new frame is saved for
    /// the next cold launch.
    func liveOutputDrawn() {
        if connectionState.isAttached {
            drewLiveOutput = true
            if coldFrame != nil { coldFrame = nil }
            cardTextHoldTakes(.rowsPlaced)
        }
        lastDrawnOutput = CACurrentMediaTime()
        saveFrameSoon()
    }
    @ObservationIgnored private var lastDrawnOutput: CFTimeInterval = 0

    /// The attached terminal's reset is placed (its replay parsed, or the
    /// replay gate or held frame ran out): the surface now shows the Mac's
    /// screen, even an empty one that sends no bytes after the reset, so a
    /// held last frame goes. Without this, an attach to an empty terminal
    /// left the cached frame over the live surface until the next output.
    func mirrorPlaced() {
        if connectionState.isAttached, coldFrame != nil { coldFrame = nil }
        if connectionState.isAttached { cardTextHoldTakes(.rowsPlaced) }
    }

    /// Saves the page's frame (for the next cold launch) at most every few
    /// seconds: called when the frame is captured, it returns the writer for
    /// that frame once rendered (ordered against later saves and a close, A5).
    public var frameSaver: (@MainActor () -> @Sendable (UIImage) -> Void)?
    @ObservationIgnored private var lastFrameSave: CFTimeInterval = 0
    @ObservationIgnored private var frameSavePending = false

    /// The page for the next cold launch, without the cursor block (R3-4):
    /// nil while it may not replace the cached frame (`TerminalFrameKeep`).
    public func frameForSaving() -> UIImage? {
        guard drewLiveOutput else { return nil }
        return TerminalFrameKeep.kept(controller?.snapshot(hidingCursor: true), drewLiveOutput: drewLiveOutput)
    }

    /// What the tab keeps as its cached frame when this host goes (cooled,
    /// or replaced by its live session): the live page once it drew the
    /// Mac's output, else the cached frame the host was given. Never a blank
    /// page, nor one from before the first attach.
    public func frameToKeep() -> UIImage? {
        if drewLiveOutput, let live = frameForSaving() ?? TerminalFrameKeep.kept(snapshot, drewLiveOutput: true) { return live }
        return restoredFrame
    }

    func saveFrameSoon() {
        guard drewLiveOutput, frameSaver != nil, !frameSavePending else { return }
        let wait = TerminalFrameSaveSchedule.delay(sinceLastSave: lastFrameSave == 0 ? .infinity : CACurrentMediaTime() - lastFrameSave)
        frameSavePending = true
        let requested = CACurrentMediaTime()
        Task { @MainActor [weak self] in
            try? await ContinuousClock().sleep(for: .seconds(wait))
            // Not while output streams (a 370 ms main-thread render): after
            // it pauses, or at most `maxWait` after the save was wanted.
            while let self, let more = TerminalFrameSaveSchedule.remainingWait(
                sinceLastOutput: CACurrentMediaTime() - self.lastDrawnOutput, sinceRequested: CACurrentMediaTime() - requested) {
                try? await ContinuousClock().sleep(for: .seconds(more))
            }
            guard let self else { return }
            frameSavePending = false
            lastFrameSave = CACurrentMediaTime()
            // Taken here, rendered off the main thread (V8 claim 7).
            guard let capture = controller?.captureForSaving(), let write = frameSaver?() else { return }
            Task.detached(priority: .utility) {
                if let image = TerminalFrameKeep.kept(capture.render(), drewLiveOutput: true) { write(image) }
            }
        }
    }

    func ingest(_ event: TerminalSessionEvent) {
        // A session that says its link state (`.connection`) is the only word on it: bytes are
        // not "attached" by themselves there. Tim, 2026-12: the phone's own "[Detached: …]" line
        // reached the page as output while the terminal was detached, the page took it for
        // attached, and a composer Send then kept no copy: its keys were dropped 10 s later and
        // the message was gone. A session that never says (a mock shell) is attached by its bytes.
        if case .connection = event { saysConnection = true }
        var connection = saysConnection && { if case .output = event { true } else { false } }()
            ? connectionState : connectionState.applying(event)
        #if DEBUG
        // A demo's link state holds while the mock shell keeps printing.
        if let held = demoHeldConnection { connection = held }
        #endif
        if connection != connectionState {
            connectionState = connection
            quietStatus.update(down: !connection.isAttached)
            linkGrace.update(down: !connection.isAttached)
        }
        // Attached again: a held composer send went out (or was dropped, which says so
        // first); a later drop must never put already-sent text back.
        if connection.isAttached { heldComposerSend = nil }
        // A new tab's keys typed before its Mac made it go once the terminal is attached.
        if connection.isAttached, !inputForAttach.isEmpty {
            let typed = inputForAttach
            inputForAttach = Data()
            session.send(typed)
        }
        switch event {
        case .output:
            // The bytes are scanned once per display frame (`scanOutput`). The Mac's terminal
            // writes again (a restarted shell): it is not over.
            if sessionExited { sessionExited = false }
            if closedOnMac { closedOnMac = false }
        case .alternateScreen(let on):
            isTUI = on
            programName = session.programName
        case .title(let text):
            title = text
            programName = session.programName
        case .exited:
            // The Mac's own words, in the top toast (``connectionLine``); the session wrote
            // nothing into the terminal.
            sessionExited = true
        case .closedOnMac:
            closedOnMac = true
        case .connection:
            break
        case .inputNotSent(let bytes) where bytes <= 0:
            // Nothing the person typed was dropped: nothing to say.
            break
        case .inputNotSent:
            composerNotice = TerminalConnectionState.inputNotSentNotice
            inputNotSentNoticeAt = noticeNow()
            keysArrivedUnderNotice = false
            // A composer send that waited out a blip and was dropped comes back to edit.
            if let held = heldComposerSend, !composerText.isEmpty, composerText == held.text {
                // Refused inside `send` itself (the hold was full or already dropped): the
                // composer keeps its text.
                composerSendRefused = true
            } else if let held = heldComposerSend, composerText.isEmpty,
               ProcessInfo.processInfo.systemUptime - held.at <= Self.heldComposerSendWindow {
                putBackComposerText(held.text)
            }
            heldComposerSend = nil
        case .inputSent:
            takeDownInputNotSentNotice(keysArrived: true)
        case .hostGrid, .hostGridOwner:
            break
        }
    }

    /// Files and links in a batch of output (the screen's per-frame batch).
    func scanOutput(_ data: Data) {
        // A full-screen program's screen is drawing, not output: its rows
        // are not paths (round 5).
        guard !isTUI else { return }
        collector.scan(data)
        if showArtifacts { scheduleReconcile() }
    }

    /// The stream scan sees a path the sender broke at the right margin as
    /// two references. The surface's screen text has logical lines (soft
    /// wraps joined, full-width rows continued), so the list is rescanned
    /// against it whenever Files and Links is open.
    func reconcileArtifactsWithScreen() {
        // Not while a TUI owns the screen (its screen is not the shell's
        // output); rows are joined only where Ghostty soft-wrapped them,
        // which its text read already does (R4-2).
        guard !isTUI, let surface = controller?.surface, let text = surface.screenText() else { return }
        collector.reconcile(screenText: text, columns: nil)
    }

    /// While Files and Links is open, the list is reconciled with the
    /// screen at most every `reconcileInterval` (reading the screen's text
    /// takes the surface lock and walks the scrollback; per output frame it
    /// would cost the main thread under a flood).
    private func scheduleReconcile() {
        guard !reconcilePending else { return }
        reconcilePending = true
        let wait = max(0, Self.reconcileInterval - (CACurrentMediaTime() - lastReconcile))
        Task { @MainActor [weak self] in
            if wait > 0 { try? await ContinuousClock().sleep(for: .seconds(wait)) }
            guard let self else { return }
            reconcilePending = false
            lastReconcile = CACurrentMediaTime()
            if showArtifacts { reconcileArtifactsWithScreen() }
        }
    }

    static let reconcileInterval: CFTimeInterval = 0.5
    @ObservationIgnored private var lastReconcile: CFTimeInterval = 0

    /// Classic cmux iOS's placeholder (iMessage's): the field is a message to the program.
    let composerPlaceholder = "Message"

    // MARK: Actions

    /// The key row's keyboard key: hide, or show for the last input target.
    public func toggleKeyboard() {
        if keyboardVisible {
            controller?.hideKeyboard()
        } else if findActive {
            // Find is on: the keyboard comes back to its field.
            findFocusRequest += 1
        } else if isTUI || directTyping {
            controller?.focusTerminal()
        } else {
            focusComposer()
        }
    }

    public func hideKeyboard() {
        controller?.hideKeyboard()
    }

    /// Opens the files-and-links sheet.
    public func showFilesAndLinks() {
        showArtifacts = true
    }

    public func paste() {
        controller?.surface.paste(nil)
    }

    /// Ctrl-<letter> to the program (`c` interrupts, `l` clears).
    public func sendControl(_ letter: Character) {
        keyBar(.chord(letter))
    }

    /// Clear Screen and Scrollback can run now: on a Mac terminal while it is attached
    /// (as on the Mac, a full-screen app is left as it is), else as Ctrl-L.
    public var canClearScreenAndScrollback: Bool {
        session.clearsHistory ? connectionState.isAttached : true
    }

    /// The Mac's Clear Screen and Scrollback (Cmd-K): the Mac's daemon clears the terminal,
    /// so its scrollback goes on the Mac and on every phone (`clear-history`). A session
    /// with no Mac behind it gets Ctrl-L.
    public func clearScreenAndScrollback() {
        guard session.clearsHistory else { return sendControl("l") }
        let session = session
        Task { @MainActor in
            do {
                try await session.clearHistory()
            } catch {
                // Nothing changed on the Mac (an inline program's input reaches into the
                // history, the link dropped): the person feels it did not clear.
                modelLog.error("clear-history failed: \(String(describing: error), privacy: .public)")
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    /// Opens a link in a cmux browser tab beside the terminal in the workspace (the page
    /// sets it, like the Mac's Cmd-click); nil when the Mac can't open tabs. Not observed:
    /// the page sets it while SwiftUI builds it.
    @ObservationIgnored public var linkOpener: (@MainActor (URL) -> Void)?

    /// Where this terminal's links open (``TerminalLinkRoute``).
    var linkRoute: TerminalLinkRoute { TerminalLinkRoute(opensOnMac: linkOpener != nil) }

    /// Who can reach `url`: a file is the Mac's; for an address the Rust classifier
    /// (`link_open_side`) reads its host.
    func linkReach(_ url: URL) -> TerminalLinkReach {
        if url.isFileURL { return .macFile }
        switch linkOpenSide(url: url.absoluteString) {
        case .phone: return .phone
        case .mac: return .mac
        case .notWeb: return .notWeb
        }
    }

    /// The selection's edit menu rows for `url` (``TerminalLinkRoute/menu(for:reach:)``).
    func linkMenu(_ url: URL) -> [TerminalLinkMenuItem] {
        linkRoute.menu(for: url, reach: linkReach(url))
    }

    /// Opens a link the person tapped or picked in the selection's menu, where
    /// ``TerminalLinkRoute`` says: Open Link in a cmux browser tab beside the terminal (the
    /// in-app browser, the Mac's Cmd-click); a tapped public page on this iPhone in a Safari
    /// view (Safari's passkeys, AutoFill and cookies work there, unlike in a web view or a
    /// page streamed from the Mac); a tapped page only the Mac reaches in that browser tab.
    public func openLink(_ url: URL, action: TerminalLinkAction = .tap) {
        switch linkRoute.destination(for: url, reach: linkReach(url), action: action) {
        case .phone(let page): if controller?.presentWebPage(page) != true { UIApplication.shared.open(page) }
        case .systemBrowser(let page): UIApplication.shared.open(page)
        case .browserTab(let page): linkOpener?(page)
        case .none: break
        }
    }

    /// Find… (the page menu, Cmd-F): the find bar, in the composer's place until it is closed.
    public func showFind() {
        controller?.presentFind()
    }

    /// Hide Find Bar (the bar's close button, Escape).
    public func hideFind() {
        controller?.dismissFind()
    }

    /// Find is on: `TerminalFindRow` stands in the composer's place.
    public internal(set) var findActive = false
    /// The bar's query; kept after Find ends, for the next one.
    var findQuery = ""
    /// The matches, and the selected one's place among them (nil: none).
    var findCount = 0
    var findSelected: Int?
    /// The bar's field holds the keyboard.
    var findFocused = false
    /// Bumped to give the bar's field the keyboard.
    var findFocusRequest = 0

    /// The bar's arrows and Return.
    func findStep(forward: Bool) {
        controller?.findStep(forward: forward)
    }

    /// Copy Mode is on (Select Text…, Shift-Cmd-M).
    public internal(set) var copyModeActive = false

    /// Select Text… (the page menu): Copy Mode with the cursor's row selected; vi keys from a
    /// hardware keyboard or the handles move it, Copy copies it.
    public func selectText() {
        controller?.presentCopyMode()
    }

    /// Copy Mode can start: the shell's rows (a full-screen app selects with a long press).
    public var canSelectText: Bool { !isTUI }

    /// The Mac's Select All: every row, scrollback included, with Copy in the edit menu.
    public func selectAll() {
        controller?.selectAllText()
    }

    /// The Mac's Scroll to Top: the first row of the scrollback.
    public func scrollToTop() {
        controller?.scrollToTop()
    }

    /// Send Text… (the page menu): asks for the text.
    public func showSendText() {
        controller?.presentSendText()
    }

    /// The Mac's Send Text…: `text` typed into the terminal as is, with no Return.
    public func sendText(_ text: String) {
        guard !text.isEmpty, connectionState.composerNotSentNotice == nil else { return }
        controller?.surface.sendText(text, pressReturn: false, fullScreenApp: isTUI)
    }

    #if DEBUG
    /// DEBUG: the controller's layout and viewport state, for demo timelines.
    public var debugState: String { controller?.debugState ?? "-" }
    #endif

    /// Grid sizes this page sent the Mac (`TerminalViewController.sendResize`),
    /// for demos and UI tests.
    public internal(set) var ptyResizesSent = 0
    /// How long a full-screen app's own redraw took to reach the screen after
    /// the soft keyboard stopped (ms, one per keyboard move that changed its
    /// rows), for demos and UI tests (`TerminalViewController.keyboardStopped`).
    public internal(set) var keyboardRedrawMs: [Int] = []
    #if DEBUG
    /// DEBUG: the terminal demo driver's last step (`TerminalDemoDriver`).
    var demoNote = "start"
    #endif

    /// Refreshes `snapshot` from the live page (the grid is about to show it).
    public func captureSnapshot() {
        // A blank frame (its surface drew nothing yet) never replaces a card that shows rows.
        if let image = controller?.snapshot(), snapshot == nil || !TerminalFrameKeep.isBlank(image) {
            cardRenders += 1
            cardSnapshotAt = CACurrentMediaTime()
            snapshot = image
            #if DEBUG
            if CommandLine.arguments.contains("-CmuxMobileDumpCard"), let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
                try? image.pngData()?.write(to: dir.appendingPathComponent("card-snapshot.png"))
            }
            #endif
        }
    }

    /// The grid is open and the page drew output (D6): its card is taken
    /// again, the frame copied here and composed off the main thread (the
    /// main-thread render was 150-370 ms under load, V8 claim 7). A capture
    /// with no presented frame keeps the card as it is.
    public func refreshCardSnapshot() {
        guard let capture = controller?.capture(hidingCursor: false), capture.surface != nil || capture.fallback != nil else { return }
        takeCard(capture)
    }

    /// The card from `capture` (the frame copied on the main thread): composed and checked for a
    /// blank frame off the main thread, then put on the card unless a newer card came first. The
    /// render on the main thread held it 739 ms as a terminal page left the screen (improve-loop,
    /// 2026-12-04: CIContext building its pipeline in `viewWillDisappear`).
    func takeCard(_ capture: TerminalPageCapture) {
        cardRenders += 1
        let serial = cardRenders
        cardSnapshotAt = CACurrentMediaTime()
        Task { @MainActor [weak self] in
            let hasCard = self?.snapshot != nil
            let image = await Task.detached(priority: .userInitiated) { () -> UIImage? in
                let image = capture.render()
                // A blank frame (a page whose surface drew nothing yet: a live neighbour not
                // streaming) never replaces a card that shows something: the dock's preview
                // and the grid's card went empty (Aziz, 2026-12-03).
                if hasCard, let image, TerminalFrameKeep.isBlank(image) { return nil }
                return image
            }.value
            // A newer card (another refresh, the grid opening) wins.
            guard let self, let image, serial == self.cardRenders else { return }
            self.snapshot = image
        }
    }
    @ObservationIgnored private var cardRenders = 0

    public func focusComposer() {
        directTyping = false
        // The field may not exist yet (a new tab whose page just appeared):
        // it then takes focus once it is in a window.
        composerFocusOnAppear = true
        composerFocusRequest += 1
    }

    /// The send button: text plus Return; empty is a bare Return (Enter), which
    /// the button offers over a full-screen app only (`ComposerSendAction`).
    /// With attachments, each is uploaded to the Mac first, then the real
    /// paths (shell-quoted) and the text go as one paste; Return follows when
    /// there was text (a prompt to run), not for paths alone, which the
    /// person finishes (`ComposerSubmit`).
    public func send() {
        guard composerMaySend() else { return }
        guard attachments.isEmpty else {
            sendAttachments(pressReturn: true)
            return
        }
        holdComposerText()
        // A draft that goes as a paste goes to the Mac's terminal as one paste
        // plus Return (`sendPasteAndSubmit`), when the session can; a one-line
        // draft typed into a full-screen app, a bare Return, or a session with
        // no Mac daemon goes through the mirror as before.
        let submit = ComposerSubmit(text: composerText, pressReturn: true, fullScreenApp: isTUI)
        let text = composerText
        #if DEBUG
        ComposerKeyTrace.sent(text)
        #endif
        composerSending = true
        let viaDaemon = submit.steps.first == .paste(text)
            && session.sendPasteAndSubmit(text, notSent: { [weak self] in self?.composerSendNotSent(text) })
        composerSending = false
        if !viaDaemon {
            controller?.surface.sendText(text, pressReturn: true, fullScreenApp: isTUI)
        } else if !composerSendRefused {
            // (It did not go through the surface, whose input brings the prompt into view.)
            controller?.revealCursorForInput()
        }
        finishComposerSend()
    }

    /// Inside `send`, handing the draft to the session.
    @ObservationIgnored private var composerSending = false

    /// The session dropped, refused or got an error for a composer send
    /// (``TerminalSession/sendPasteAndSubmit(_:notSent:)``): never silent.
    /// The notice shows and the text comes back to an empty composer (one the
    /// person typed into since keeps what they typed).
    private func composerSendNotSent(_ text: String) {
        composerNotice = TerminalConnectionState.composerSendNotSentNotice
        heldComposerSend = nil
        if composerSending {
            composerSendRefused = true
        } else if composerText.isEmpty {
            putBackComposerText(text)
        }
    }

    /// Keys waiting for the first attach (`sendOnceAttached`).
    @ObservationIgnored var inputForAttach = Data()
    /// A composer send made while the terminal is not attached (a blip): the
    /// session holds its keys, and drops them if the terminal does not come
    /// back in time. Its text, with when it was sent, comes back then.
    @ObservationIgnored var heldComposerSend: (text: String, at: TimeInterval)? {
        // A held send is still the draft until the Mac has it (``draftToKeep``).
        didSet { if oldValue?.text != heldComposerSend?.text { onDraftChange?() } }
    }
    /// How long after a held send its text may come back (the session's hold, with room for the attach).
    static let heldComposerSendWindow: TimeInterval = 30

    /// The session refused the composer's text while `send` was handing it over.
    @ObservationIgnored var composerSendRefused = false

    /// Empties the composer after a send, unless the session refused the text on the spot.
    private func finishComposerSend() {
        if composerSendRefused {
            composerSendRefused = false
        } else {
            composerText = ""
        }
    }

    private func holdComposerText() {
        // A refusal is about this send only: a stale one never keeps the next send's text.
        composerSendRefused = false
        heldComposerSend = connectionState.isAttached || composerText.isEmpty
            ? nil : (composerText, ProcessInfo.processInfo.systemUptime)
    }

    /// Voice mode's prompt: the user's words typed into the terminal with
    /// Return, as the composer's send does, without touching the draft. Words
    /// for a Mac that can't take them now are dropped, never queued (D5).
    /// Returns false when nothing was typed.
    @discardableResult
    public func sendVoicePrompt(_ text: String) -> Bool {
        guard connectionState.composerNotSentNotice == nil, let controller else { return false }
        controller.surface.sendText(text, pressReturn: true, fullScreenApp: isTUI)
        return true
    }

    public func sendWithoutReturn() {
        guard composerMaySend() else { return }
        guard attachments.isEmpty else {
            sendAttachments(pressReturn: false)
            return
        }
        holdComposerText()
        controller?.surface.sendText(composerText, pressReturn: false, fullScreenApp: isTUI)
        finishComposerSend()
    }

    /// When "keys were not sent" went up, on ``noticeNow``.
    @ObservationIgnored private var inputNotSentNoticeAt: TimeInterval = 0
    /// A typed key reached the Mac while the notice was still held on screen.
    @ObservationIgnored private var keysArrivedUnderNotice = false
    /// The clock the notice's hold is measured on (tests move it).
    @ObservationIgnored var noticeNow: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// "Keys were not sent" goes once a typed key reached the Mac, but stays on screen for
    /// ``TerminalConnectionState/inputNotSentNoticeHold`` first: a key that arrives sooner is
    /// remembered and the notice goes when the hold ends (``inputNotSentNoticeHoldEnded()``).
    private func takeDownInputNotSentNotice(keysArrived: Bool) {
        guard composerNotice == TerminalConnectionState.inputNotSentNotice else { return }
        if keysArrived { keysArrivedUnderNotice = true }
        guard keysArrivedUnderNotice else { return }
        let shownFor = noticeNow() - inputNotSentNoticeAt
        composerNotice = TerminalConnectionState.noticeAfterInputSent(composerNotice, shownFor: shownFor)
        guard composerNotice != nil else { return }
        let left = TerminalConnectionState.inputNotSentNoticeHold - shownFor
        let shownAt = inputNotSentNoticeAt
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(left))
            // A notice that went up again since is a new one with its own hold.
            guard let self, self.inputNotSentNoticeAt == shownAt else { return }
            self.inputNotSentNoticeHoldEnded()
        }
    }

    /// The notice's hold ended: it goes if a typed key reached the Mac meanwhile.
    func inputNotSentNoticeHoldEnded() {
        takeDownInputNotSentNotice(keysArrived: false)
    }

    /// The Mac's terminal can take a command now. Otherwise the text stays in
    /// the composer, marked not sent: it is never queued to run whenever the
    /// Mac comes back (termfix-r13 D5: a command ran 15.4 minutes later).
    private func composerMaySend() -> Bool {
        if let notice = connectionState.composerNotSentNotice {
            composerNotice = notice
            return false
        }
        composerNotice = nil
        return true
    }

    /// The draft changed (the composer's `onChange`). The person's own edit means an old "not
    /// sent" note no longer applies to it; the text this page put back itself
    /// (``putBackComposerText(_:)``) is not an edit, so the note stays until the person edits.
    func composerEdited() {
        guard composerText != composerTextPutBack else { return }
        composerTextPutBack = nil
        if composerNotice != nil { composerNotice = nil }
    }

    /// The text this page last put into the composer itself, not typed by the person.
    @ObservationIgnored private var composerTextPutBack: String?

    /// Puts `text` into the composer for the person: a send that was not sent coming back, a
    /// draft carried over from the page this one replaces, or the tab's draft from disk. The
    /// composer's change for it is not an edit (``composerEdited()``): the "not sent" line it
    /// comes with stays (#74240's cold launch put the text back and cleared the line at once).
    func putBackComposerText(_ text: String) {
        composerTextPutBack = text
        composerText = text
    }

    /// Pastes every attachment's path on the Mac (shell-quoted) and the composer's text, as one
    /// paste. The attachments uploaded as they were added: Send is refused until each is on the
    /// Mac (the button is disabled meanwhile), so nothing waits after the tap and a key typed
    /// right after it stays in the composer (pair run V9, #82030).
    private func sendAttachments(pressReturn: Bool) {
        guard !uploads.blocksSend else {
            // retry-prompt-ok: only once an upload was cancelled by the person or failed past the quiet
            // bound (AttachmentUploads retries by itself until then, and in the background after).
            attachmentError = uploads.isUploading ? nil : "Retry or remove the attachments that didn't upload."
            return
        }
        let paths = attachments.compactMap { uploads.path($0.id.uuidString) }
        guard paths.count == attachments.count else { return }
        attachmentError = nil
        let submit = ComposerSubmit(attachmentPaths: paths, text: composerText, pressReturn: pressReturn)
        controller?.surface.perform(submit)
        composerText = ""
        attachments.removeAll()
        uploads.removeAll()
    }

    /// Attachments added before the page had a Mac go now that it has one.
    private func retryUploadsWaitingForAMac() {
        for attachment in attachments where uploads.phase(attachment.id.uuidString) == .failed(message: uploads.offlineMessage) {
            uploads.retry(attachment.id.uuidString)
        }
    }

    static func message(_ error: any Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }


    func addAttachment(_ attachment: ComposerAttachment) {
        attachments.append(attachment)
        attachmentError = nil
        do {
            uploads.add(id: attachment.id.uuidString, payload: try attachment.payload(), name: attachment.name)
        } catch {
            uploads.fail(attachment.id.uuidString, message: Self.message(error))
        }
    }

    func cancelUpload(_ id: ComposerAttachment.ID) { uploads.cancel(id.uuidString) }
    func retryUpload(_ id: ComposerAttachment.ID) { uploads.retry(id.uuidString) }

    /// A tapped attachment, before sending: every attachment opens full screen, to swipe between.
    func previewAttachment(_ id: ComposerAttachment.ID) {
        let request = FilePreviewRequest(files: attachments.map(\.localFile), startingAt: id.uuidString)
        controller?.presentFilePreview(request)
    }

    func removeAttachment(_ id: ComposerAttachment.ID) {
        attachments.removeAll { $0.id == id }
        uploads.remove(id.uuidString)
        if attachments.isEmpty { attachmentError = nil }
    }

    func clearAttachmentError() { attachmentError = nil }

    // MARK: Key bar

    #if DEBUG
    /// The bench's: Jump to bottom hidden and shown in one step (`TerminalViewController`).
    public func hideAndShowJumpRow() { controller?.hideAndShowJumpRow() }

    /// Demo drivers (`ws-terminal-composer`): a draft, with two photos and a
    /// file attached when asked, for gallery captures of the composer.
    public func demoFillComposer(_ text: String, attachments withAttachments: Bool) {
        composerText = text
        guard withAttachments else { return }
        let colors: [UIColor] = [.systemOrange, .systemTeal]
        for (index, color) in colors.enumerated() {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 168, height: 168)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 168, height: 168))
                UIColor.white.withAlphaComponent(0.35).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 40, y: 40, width: 88, height: 88))
            }
            addAttachment(ComposerAttachment(kind: .image, name: "Photo \(index + 1).png", thumbnail: image, data: image.pngData()))
        }
        addAttachment(ComposerAttachment(kind: .file, name: "build.log", data: Data(repeating: 0x61, count: 18_432)))
    }

    /// Demo drivers (`ws-terminal-composer` with `CMUX_MOBILE_DEMO_ATTACH`): the plan's attachments,
    /// added one after another over the demo's throttled link, each uploading as it lands.
    public func demoAttach(_ plan: DemoUploadPlan) async {
        uploader = ThrottledUploadLink.uploader(bytesPerSecond: plan.bytesPerSecond, failing: plan.failing)
        let hues: [UIColor] = [.systemOrange, .systemTeal, .systemPurple, .systemGreen]
        for index in plan.kinds.indices {
            let name = plan.name(index)
            let kind = plan.kinds[index]
            let thumbnail = UIGraphicsImageRenderer(size: CGSize(width: 168, height: 168)).image { context in
                (kind == .video ? UIColor.systemIndigo : hues[index % hues.count]).setFill()
                context.fill(CGRect(x: 0, y: 0, width: 168, height: 168))
                UIColor.white.withAlphaComponent(0.35).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 40, y: 40, width: 88, height: 88))
            }
            switch kind {
            case .image:
                // A photo's real bytes are a few hundred KB: the demo sends `bytes / 4` of PNG-sized data.
                let data = thumbnail.pngData().map { png in
                    var data = png
                    while data.count < plan.bytes / 4 { data.append(png) }
                    return data
                }
                addAttachment(ComposerAttachment(kind: .image, name: name, thumbnail: thumbnail, data: data))
            case .video:
                addAttachment(ComposerAttachment(kind: .video, name: name, thumbnail: thumbnail, byteCount: plan.bytes,
                                                 fileURL: plan.file(name)))
            case .file:
                addAttachment(ComposerAttachment(kind: .file, name: name, byteCount: plan.bytes, fileURL: plan.file(name)))
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Demo drivers (`ws-terminal-composer` with `CMUX_MOBILE_DEMO_COMPOSER=sending`): attachments
    /// upload over an in-process link that takes `bytesPerSecond` (``ThrottledUploadLink``),
    /// through the app's own ``LinkUpload``, so captures see real progress on a slow network.
    public func demoSlowUploads(bytesPerSecond: Int, failing: Set<String> = []) {
        uploader = ThrottledUploadLink.uploader(bytesPerSecond: bytesPerSecond, failing: failing)
    }

    /// Demo drivers (`ws-terminal-reattach`): the session's link changes as a
    /// live session reports it. A state that is not attached holds until the
    /// next `demoConnection`, so the mock shell's output (which a live link
    /// reads as attached) does not end it.
    public func demoConnection(_ state: TerminalConnectionState) {
        demoHeldConnection = state.isAttached ? nil : state
        ingest(.connection(state))
    }

    /// Demo drivers (`ws-terminal-armed`): arms a modifier as its key-row tap does.
    public func demoArm(_ modifier: TerminalStickyModifiers.Modifier) {
        guard let surface = controller?.surface else { return }
        surface.tapSticky(modifier)
        sticky = surface.input.sticky
    }
    #endif

    func keyBar(_ key: KeyBarKey) {
        guard let surface = controller?.surface else { return }
        // Keys that leave the terminal (classic: paste, zoom, compose, hide)
        // first turn off an armed modifier, so it cannot linger unseen.
        let resetsModifiers: Bool = switch key {
        case .paste, .zoomOut, .zoomIn, .composer, .hideChrome, .launcher, .custom: true
        default: false
        }
        if resetsModifiers { surface.input.sticky.reset() }
        switch key {
        case .escape: surface.sendKey(usage: TerminalHIDUsage.escape)
        case .tab: surface.sendKey(usage: TerminalHIDUsage.tab)
        case .returnKey: surface.sendKey(usage: TerminalHIDUsage.enter)
        case .control, .alternate, .command, .shift:
            if let modifier = key.modifier { surface.tapSticky(modifier) }
        case .up: surface.sendKey(usage: TerminalHIDUsage.up)
        case .down: surface.sendKey(usage: TerminalHIDUsage.down)
        case .left: surface.sendKey(usage: TerminalHIDUsage.left)
        case .right: surface.sendKey(usage: TerminalHIDUsage.right)
        case .home: surface.sendKey(usage: TerminalHIDUsage.home)
        case .end: surface.sendKey(usage: TerminalHIDUsage.end)
        case .pageUp: surface.sendKey(usage: TerminalHIDUsage.pageUp)
        case .pageDown: surface.sendKey(usage: TerminalHIDUsage.pageDown)
        case .chord(let letter): surface.sendControl(letter)
        case .symbol(let text): surface.perform(surface.input.insertText(text))
        case .launcher(let launcher):
            // Typed with its Return in one go, as classic sent its bytes.
            surface.perform([.text(launcher.command)])
            if launcher.pressesReturn { surface.sendKey(usage: TerminalHIDUsage.enter) }
        case .paste: surface.paste(nil)
        case .zoomOut, .zoomIn: zoom(larger: key == .zoomIn)
        case .composer: composeKeyTapped()
        case .hideChrome: setChromeHidden(true)
        case .function(let number):
            if let usage = KeyBarStroke.functionKey("f\(number)") { surface.sendKey(usage: usage) }
        case .custom(let custom):
            switch custom.kind {
            case .text:
                if !custom.value.isEmpty { surface.perform([.text(custom.value)]) }
                if custom.pressesReturn { surface.sendKey(usage: TerminalHIDUsage.enter) }
            case .keys:
                // Each stroke as written, with no sticky modifier mixed in.
                if case .success(let strokes) = KeyBarStroke.parse(custom.value) {
                    surface.perform(strokes.flatMap(\.actions))
                }
            }
        }
        sticky = surface.input.sticky
    }

    /// The key row's zoom keys: one point smaller or larger, saved as the
    /// terminal's font size (the surface follows the preference).
    private func zoom(larger: Bool) {
        let defaults = UserDefaults.standard
        let size = CmuxMobilePreferences.terminalFontSize(defaults)
        let next = TerminalFontZoom(sizes: CmuxMobilePreferences.terminalFontSizes).step(size, larger: larger)
        guard next != size else { return }
        defaults.set(next, forKey: CmuxMobilePreferences.Key.terminalFontSize)
    }

    /// The compose key (classic cmux iOS's `ComposerDockState`): open and
    /// focus, reveal and focus, or close only a shown, focused composer.
    func composeKeyTapped() {
        let dock = ComposerDockState(chromeHidden: chromeHidden, composerPresented: composerPresented,
                                     fieldFocused: composerFocused)
        switch dock.intentForComposeKeyTap() {
        case .openComposer, .revealAndFocusComposer:
            setChromeHidden(false)
            composerPresented = true
            focusComposer()
        case .closeComposer:
            // The keyboard stays up and keys go to the terminal (classic hands
            // first responder over instead of dropping the keyboard).
            composerPresented = false
            controller?.focusTerminal()
        }
        controller?.dockChanged()
    }

    /// Hide Toolbar: the key row, the composer and the keyboard go away until
    /// the next terminal tap. The composer and its draft stay as they were.
    func setChromeHidden(_ hidden: Bool) {
        guard chromeHidden != hidden else { return }
        chromeHidden = hidden
        if hidden { controller?.hideKeyboard() }
        controller?.dockChanged()
    }

    /// The composer is about to insert `text`. With ctrl or alt on, the key
    /// goes to the terminal instead (SPEC M1); returns false then.
    func composerShouldInsert(_ text: String) -> Bool {
        guard let surface = controller?.surface, let actions = surface.input.composerKey(text) else { return true }
        surface.perform(actions)
        sticky = surface.input.sticky
        return false
    }

    func joystick(_ direction: JoystickDirection) {
        keyBar(direction.key)
    }

    // MARK: Scrolling

    public func scrollToBottom() {
        controller?.scrollToBottom(animated: true)
    }
}

/// A photo, video or file waiting in the composer, with its bytes (or the
/// local file holding them) to upload.
public struct ComposerAttachment: Identifiable, Sendable {
    public enum Kind: Sendable { case image, video, file }
    public let id = UUID()
    public var kind: Kind
    public var name: String
    public var thumbnail: UIImage?
    public var byteCount: Int?
    public var data: Data?
    /// A file on the phone (a picked video's local copy, a picked file),
    /// streamed to the Mac at send without reading it whole.
    public var fileURL: URL?

    public init(kind: Kind, name: String, thumbnail: UIImage? = nil, byteCount: Int? = nil, data: Data? = nil, fileURL: URL? = nil) {
        self.kind = kind
        self.name = name
        self.thumbnail = thumbnail
        self.byteCount = byteCount ?? data?.count
        self.data = data
        self.fileURL = fileURL
    }

    struct Unreadable: Error, LocalizedError {
        var errorDescription: String? { "its contents couldn't be read on this iPhone" }
    }

    /// The attachment as the file preview reads it.
    public var localFile: LocalFile {
        LocalFile(id: id.uuidString, name: name, data: data, isImage: kind == .image, fileURL: fileURL)
    }

    func payload() throws -> LinkUpload.Payload {
        if let data { return .data(data) }
        if let fileURL { return .file(fileURL) }
        throw Unreadable()
    }
}
#endif
