import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileTransport
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "terminal")

/// A terminal tab on the Mac, attached over its own `daemon` channel
/// (cmux-tui protocol, `cmux-tui/spec/commands.md` and `events.md`):
///
/// - `attach-surface {surface}` (bytes mode). The `vt-state` replay and the
///   live `output` chunks are fed to the local Ghostty mirror in order; a
///   `resized` event (protocol 6+) resets the mirror (`ESC c`) and replays.
///   `detached` attaches again unless the Mac says the terminal is gone, or
///   someone disconnected this view on purpose (``DaemonTerminalDetach``).
/// - Latest screen first (`attach-replay-history-rows-v1`, cmuxterm-hq#7231):
///   against a daemon that lists it, the attach asks for the screen alone
///   (`replay_history_rows`), so the terminal is live after one screen of
///   bytes instead of its whole scrollback. Older rows come when the reader
///   scrolls up to them (``loadOlderHistory()``): a second attach with
///   ``historyChunkRows`` more rows replaces the first. An older daemon gets
///   no field and replays the whole history, as before.
/// - Input: `send {surface, bytes}` (base64), in order, one per main-queue
///   turn and batched while one is being written, several unanswered at
///   once (``drainInput()``), on its own `daemon` channel on the link's input lane
///   (PROTOCOL.md "Lanes"), so a keystroke or ^C never waits behind the
///   output it should interrupt. Until that channel is open (or when it
///   fails) input goes on the attach channel.
/// - Size: `resize-surface {surface, cols, rows}` with the phone's TUI grid,
///   on the attach channel (the daemon gives geometry authority to the
///   attaching client), only while the terminal is on screen
///   (``setClaimsSize(_:)``). Hidden, it sends `release-surface-size` and no
///   size until it is shown again; stopped, it releases before the channel
///   closes; while it claims, it refreshes the Mac's size lease
///   (`size-lease-v1`) every ``sizeLeaseRefresh`` (PROTOCOL.md, "Terminal
///   size claims").
///
/// - Shared sizing (`shared-sizing-v1`, PROTOCOL.md "Terminal sizing
///   policy"): the attach reply and `size-state` events feed ``sizing``, the
///   terminal's live size state (who is connected, the size each one asks
///   for, who sets the grid). Typing, pasting or tapping the terminal sends
///   `note-size-activity` (at most once a second, only while this view does
///   not set the grid), so the Mac's "Prefer the Active Device" can pick the
///   phone: keystrokes go on the input lane, another connection, and never
///   count as this view's activity by themselves.
///
/// The alternate screen flag is derived from the bytes (no event carries it).
///
/// A channel that ends (with or without `detached`) is a dropped link (background,
/// transport switch, Mac restart), not the end of the terminal: the session
/// waits, and ``reconnect()`` (the coordinator calls it on every new link)
/// attaches again, resetting the mirror before the replay and restoring the
/// size.
@MainActor
public final class DaemonTerminalSession: TerminalAttachAheadSession {
    /// The daemon surface the terminal is on. A daemon that restarted
    /// (crash, update) numbers its surfaces again; a reattach follows the
    /// terminal by ``terminalID`` (`resolve-terminal`).
    public private(set) var surface: Int
    /// The Mac terminal's durable id (`terminal_id`, `term_…`), when known.
    public private(set) var terminalID: String?
    /// The tab's durable id (`tab_resource_id`) when the Mac's list names no terminal for it (the
    /// second slim row, `list-workspaces-slim-v2`): a reattach asks where the tab is by it.
    public private(set) var tabResourceID: String?
    /// The run of the Mac's daemon in which ``surface`` named ``terminalID`` (`generation`: of the
    /// list the tab was opened from, or of the Mac's last `resolve-terminal` answer). A daemon
    /// that restarted numbers its surfaces again, so the number alone may name another terminal:
    /// every attach sends the two (`expected_generation`, `expected_terminal_id`), and the Mac
    /// refuses a number from another run instead of attaching whatever holds it now.
    public private(set) var generation: String?
    /// Made from what the phone kept of this tab (`KeptTerminals`), before its Mac's list was read
    /// in this run: the surface and the terminal id are a guess until the Mac confirms them. The
    /// first attach asks where the terminal is and goes on only when it is on this surface; any
    /// other answer waits for the list (``waitsForList``, ``listed(terminalID:)``). False once the
    /// list named the tab.
    public private(set) var fromKept: Bool
    /// The Mac did not confirm the kept terminal on this surface: nothing is attached and nothing
    /// is tried until the list names the tab (``listed(terminalID:)``).
    public private(set) var waitsForList = false
    /// The kept terminal was not confirmed (told once, on the main actor): its owner forgets it.
    public var onKeptStale: (@MainActor () -> Void)?
    public private(set) var programName: String
    public private(set) var isAlternateScreen = false
    /// The Mac terminal's rows (`vt-state`, `resized`), else the size asked for.
    public var remoteRows: Int? { reportedRows ?? lastSize?.rows ?? 24 }
    private var reportedRows: Int?
    /// The Mac's grid changed since the screen was last told (``TerminalSessionEvent/hostGrid(columns:rows:)``).
    private var hostGridChanged = false
    /// The Mac terminal's columns (`vt-state`, `resized`); nil before the
    /// first attach. The screen renders this grid when it is not the phone's.
    /// Nil while a page that adopted an attach ahead holds the Mac's grid for
    /// its claim (``adoptAhead``): the page lays out at its own width meanwhile.
    public var remoteColumns: Int? { adoptedGridHeld && reclaimHold.isHolding ? nil : reportedColumns }
    /// The owner the screen was last told (``TerminalSessionEvent/hostGridOwner(_:)``).
    private var toldHostGridOwner: String??

    /// Tells the screen when the device that sets the grid changed.
    private func noteHostGridOwner() {
        let name = hostGridOwnerName
        guard toldHostGridOwner != .some(name) else { return }
        toldHostGridOwner = .some(name)
        handler?(.hostGridOwner(name))
    }

    /// The device that sets the Mac's grid, when it is not this phone.
    public var hostGridOwnerName: String? {
        guard let state = sizing.state, !sizing.selfIsOwner, let owner = state.owners.first,
              let row = state.participants.first(where: { $0.id == owner }) else { return nil }
        return row.deviceName ?? row.displayName
    }
    /// The last attach or send failure (shown nowhere yet; logged).
    public private(set) var lastError: String?

    /// The raw failure for `lastError`, which goes to the log only (never on
    /// screen): the Mac's own words, so a log reads "unknown surface 9" and not
    /// the sentence a person sees.
    nonisolated static func diagnostic(_ error: any Error) -> String {
        if let error = error as? LinkError { return error.message.isEmpty ? error.code : String(error.message.prefix(160)) }
        return String(error.localizedDescription.prefix(160))
    }

    /// The terminal's shared size state, live while attached to a daemon
    /// with `shared-sizing-v1`.
    public let sizing = TerminalSizingLive()
    /// The daemon takes `note-size-activity` (it listed `shared-sizing-v1`).
    private var sharedSizing = false
    /// The daemon takes `replay_history_rows` (it listed
    /// `attach-replay-history-rows-v1`, and its lane did not refuse it).
    private var tailReplay = false
    /// The daemon lists `send-expect-agent-v1`: `send` takes `submit` with
    /// `paste` (``sendPasteAndSubmit(_:notSent:)``). An older daemon ignores `submit`
    /// and would paste the draft with no Return: it gets the mirror's paste.
    private var pasteSubmit = false
    /// The `agent-cli-frame` stream and the newest frame this mirror drew
    /// (`agent-cli-hybrid-v1`): a reattach names them, so the Mac sends what changed
    /// since that frame instead of the whole screen.
    private var hybridResume: (stream: String, frame: Int)?
    /// Agent CLI frames this session could not draw (``DaemonTerminalInbound/hybridFallback(reason:)``).
    /// The first makes a full resync (an attach that names no frame: a keyframe); after the
    /// second the session attaches in bytes mode (it declares no hybrid capability).
    private(set) var hybridFallbacks = 0
    /// The attach whose frame failed is closing: attach again once it has.
    private var resyncAfterClose = false
    /// The session declares the hybrid capabilities: the setting is on and its frames did
    /// not fail twice.
    private var hybridWanted: Bool { Self.agentCLIHybridEnabled(agentCLIHybridDefaults) && hybridFallbacks < 2 }
    /// Where the setting is read (tests give each session its own).
    var agentCLIHybridDefaults: UserDefaults = .standard
    /// History rows the next attach asks for above the screen (nil: all of
    /// them). Grows by ``historyChunkRows`` with each ``loadOlderHistory()``,
    /// and a reattach keeps it, so a reader keeps the rows they had.
    private(set) var historyAllowance: Int? = DaemonTerminalSession.initialHistoryRows
    /// Rows of the Mac's history older than the mirror's oldest row (the
    /// last `vt-state`'s `history_rows_omitted`; 0: the mirror has them all).
    public private(set) var historyRowsOmitted = 0
    public var historyRowsAsked: Int? { tailReplay ? historyAllowance : nil }
    /// The attach a ``loadOlderHistory()`` replaces, while the new one is out.
    private var replacing: DaemonClient?
    /// Rows of history the first attach asks for: none, the screen alone.
    static let initialHistoryRows = 0
    /// Rows each ``loadOlderHistory()`` adds (a bounded chunk: about 200 KB
    /// of a typical shell's history).
    static let historyChunkRows = 2_000
    /// When the last `note-size-activity` went out (``now``'s clock).
    private var lastActivityNote: TimeInterval?
    /// At most one activity note per this many seconds.
    static let activityNoteInterval: TimeInterval = 1

    private let open: @Sendable () async throws -> DaemonClient
    private let clientInfo: [String: String]
    private let openInput: (@Sendable () async throws -> DaemonClient)?
    private var client: DaemonClient?
    /// The input-lane channel for `send`, once open.
    private var inputClient: DaemonClient?
    /// The attach channel was given up for being behind the terminal's output (the liveness
    /// check, with the link just proven by a second channel) and the input lane was not: keys
    /// keep going on the lane while the terminal attaches again. Under output faster than the
    /// link that reattach comes every 8 to 10 s and takes 2.5 to 6 s, and each one held every
    /// key typed meanwhile until it finished (pair, 2026-12-14: 7 to 10 of 20 keys 1 to 7 s
    /// late). The lane is its own daemon connection with none of that output on it.
    private var keepsInputLane = false
    /// Whether a typed key can go to the Mac now.
    private var takesKeys: Bool { attached || (keepsInputLane && inputClient != nil && !ended) }
    /// Keystrokes not yet sent, with when they were typed; sent as one
    /// `send` (``drainInput()``). Keys older than `inputHoldLimit` when the
    /// terminal can take them are dropped, never sent late (termfix-r13 D5:
    /// a command typed during an outage ran 15.4 minutes later).
    /// `typed`: the person's own input; false for Ghostty's replies to
    /// terminal queries (``sendReply(_:)``), which are never "keys not sent".
    /// `key`: a batch that may already have reached the Mac, put back to go
    /// again once, alone and under its first `send` key (``sendKeys``); nil
    /// for new keys. `paste`: the bytes are the composer's draft (UTF-8), sent
    /// alone as `send {text, paste:true, submit:true}` (``sendPasteAndSubmit(_:notSent:)``).
    private var input: [(bytes: Data, at: TimeInterval, detached: Bool, typed: Bool, key: String?, paste: Int?)] = []
    /// The Mac's daemon lists `send-key-v1` (its latest `identify`): a `send`
    /// carries a key, and one with a key it already applied writes nothing.
    /// A batch that may have arrived before its channel failed is then sent
    /// again once under the same key instead of dropped with "keys not sent"
    /// (Leo, 2026-11-21: "there's like a sort of like double send type
    /// thing": the dropped text went back to the composer, and a second Send
    /// typed it twice when the first had arrived).
    private var sendKeys = false
    /// A composer paste's "not sent" call, by its id in `input` (`paste`):
    /// called once when the paste is dropped, refused or answered with an
    /// error, and forgotten once the daemon answers it.
    private var pasteNotSent: [Int: @MainActor () -> Void] = [:]
    private var nextPaste = 0
    /// Keys queued while detached expired: everything typed until the next
    /// attach is refused, so no fragment of a command (its last 2 s) can
    /// reach the shell after the rest was dropped (r13 review).
    private var refusingInput = false
    /// How long typed keys may wait for the terminal (a blip) before they
    /// are dropped and the screen is told (seconds). An LTE handover or a
    /// relay reconnect takes a few seconds; 2 s dropped the keys of most
    /// blips and said so (Leo, 2026-11-12, on LTE: "thjs chatters too often
    /// with connectivity"). 10 s rides those out and still never runs a
    /// command long after it was typed (termfix-r13 D5).
    public static let inputHoldLimit: TimeInterval = 10
    /// At most this many typed bytes wait for a detached terminal; past it
    /// the queue is dropped as an expired one is (a long paste into a dead
    /// link is not replayed whole into whatever runs when it comes back).
    public static let inputHoldBytes = 16 * 1024
    /// The clock the hold is measured on (tests inject one).
    var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// The clock the self-recovery runs on: the liveness check's ticks, its ping's timeout and
    /// the instants it compares (a key or lease renewal unanswered since, the last proof the
    /// channel is alive), the automatic reattach's delay, the reattach backoff and the size
    /// lease's refresh. Production uses `ContinuousClock`; a test gives a clock it moves by
    /// hand, so what it sees does not depend on how busy the Mac running it is.
    let clock: any Clock<Duration>
    /// `clock`'s now as `ContinuousClock` instants (``ClockInstants``).
    private let instants: ClockInstants
    /// A `send` is being written (writes go one after another, in order).
    private var inputWriting = false
    /// Sends written and not yet answered, all on `inputTarget`.
    private var inputInFlight = 0
    private var inputTarget: DaemonClient?
    /// A send failed: no new one until the others on its channel settle.
    private var inputRecovering = false
    /// The input lane given up because a `send` got no answer: its other
    /// unanswered sends are not sent again either.
    private var abandonedInputLane: DaemonClient?
    /// Unanswered sends allowed at once: about a second of scroll frames, so
    /// a lost reply does not stop input (later sends keep both directions
    /// moving, and the loss is repaired by duplicate ACKs).
    static let maxInputInFlight = 64
    /// A missing input reply frees its slot and reports uncertain delivery.
    var inputRequestDeadline: Duration = .seconds(10)
    /// How long a `send` may go unanswered before ``armTailProbe()`` writes
    /// `ping`s behind it: many round trips, well under the 1 s RTO.
    var tailProbeDelay: Duration = .milliseconds(150)
    /// Writes and answers so far: a probe fires only if none came since it was armed.
    private var inputProgress = 0
    private var tailProbe: Task<Void, Never>?
    /// Sends written and not yet answered (tests).
    var inputsInFlight: Int { inputInFlight }
    /// A tail probe is armed (tests).
    var tailProbeArmed: Bool { tailProbe != nil }
    /// A drain of the queued input is scheduled and has not run (tests): once it ran, what it
    /// would write is written or held, so a test reads the outcome instead of sleeping.
    var inputDrainPending: Bool { inputDrainScheduled }
    private var nextInputBatch = 0
    /// Batches of the failed channel, held until its sends all settle.
    /// `key`: the batch's `send` key (nil: the Mac takes none); `resent`: it
    /// was already a resend under that key; `spent`: a resend the input lane
    /// left unanswered, which does not go again (``inputSettled()``).
    private var inputFailed: [(number: Int, bytes: Data, at: TimeInterval, written: Bool, typed: Int, key: String?, resent: Bool, spent: Bool, paste: Int?)] = []
    private var inputDrainScheduled = false
    private var handler: (@MainActor (TerminalSessionEvent) -> Void)?
    /// Decodes lines given to `handle(_:)` (the attach stream has its own, off the main actor).
    private var lineParser: DaemonTerminalEventParser
    private var inbox: DaemonTerminalInbox?
    private var outputPaused = false
    private var eventTask: Task<Void, Never>?
    /// Resizes go out one at a time, in order, on the attach channel.
    private var outbox: [Outgoing] = []

    private enum Outgoing: Sendable {
        case size(columns: Int, rows: Int)
        /// `release-surface-size`: the terminal left the screen.
        case release
    }

    /// Whether this phone's size should count on the Mac now (the terminal
    /// is on screen in the foreground app). Set by ``setClaimsSize(_:)``.
    private var claimsSize = true
    /// The Mac's grid while this page is hidden, held until a claim brings
    /// the phone's grid back (`TerminalReclaimHold`).
    private var reclaimHold = TerminalReclaimHold()
    /// Shows what is held when a claim has not brought the phone's grid back.
    private var reclaimDeadline: Task<Void, Never>?
    /// How long a claim may take (tests shorten it).
    var reclaimWait: Duration = TerminalReclaimHold.reclaimWait
    /// The Mac holds a size of this session's now (a sized attach or a
    /// `resize-surface` went out, and no release after it).
    private var sizeClaimed = false
    /// The daemon lists `size-lease-v1` or `size-lease-v2`: a claim lasts
    /// only while refreshed.
    private var leased = false
    /// The daemon lists `size-lease-v2`: its lease is 8 s, not 45 s.
    private var shortLease = false
    /// How often a claimed size is sent again under `size-lease-v1` (the
    /// daemon's lease is 45 s).
    var sizeLeaseRefresh: Duration = .seconds(15)
    /// How often under `size-lease-v2` (the daemon's lease is 8 s, so three
    /// refreshes may go missing).
    var shortLeaseRefresh: Duration = .seconds(2)
    /// On screen, the Mac answered the phone's claim with another grid and
    /// kept it past ``reclaimWait`` (its policy keeps that grid): its grid
    /// changes are shown as they come, not held, until the phone's grid is
    /// back or the page claims again.
    private var macKeepsGrid = false
    /// The replay of an attach that carried the phone's size is coming: its
    /// grid is the Mac's answer to that size (``keepsAttachAnswer()``).
    private var attachAnswerPending = false
    /// Releases sent at once (``releaseNow()``) and not answered yet: a stop
    /// still sends its own, answered release before it closes the channel.
    private var releasesInFlight = 0
    /// When this view last told the Mac its size (a sized attach or a
    /// `resize-surface`). A grid the phone did not ask for that arrives
    /// within ``claimAnswerWindow`` of it is that claim's own round trip (an
    /// attach's replay of the Mac's old grid), not a lost claim.
    private var lastClaimAt: ContinuousClock.Instant?
    /// How long a claim is still being answered (tests shorten it).
    var claimAnswerWindow: Duration = .milliseconds(1500)
    /// Claims ``claimAgain()`` sent (tests read it synchronously: it is set
    /// in the same turn as the grid that caused it).
    private(set) var reclaimsSent = 0
    private var leaseTask: Task<Void, Never>?
    private var draining = false
    /// The request `drain()` has on its way (while `draining`) is a size.
    private var drainingSize = false
    /// Bumped on every show/hide (``setClaimsSize(_:)``): a size `drain()` took
    /// under an older one is stale and never sent (a hide and show between
    /// queuing and sending queued the current size again).
    private var claimGeneration = 0
    private var pendingSize: (columns: Int, rows: Int)?
    /// The grid last asked for, put back after a reattach.
    private var lastSize: (columns: Int, rows: Int)?
    private var attached = false
    private var attaching = false
    /// The person's Retry dropped the attach in flight (``retryNow()``): it ends without
    /// retrying, and a fresh one starts as it does.
    private var attachSuperseded = false
    /// The terminal is gone (the Mac said it exited or is no longer open, or a `detached`
    /// with no id to ask about it): never reattach.
    private var ended = false
    /// Someone disconnected this view on purpose (`detached` `disconnected-by` or
    /// `superseded`): the page's top toast says so, and only the person attaches again (Retry or a
    /// key), never the session by itself or a new link (``DaemonTerminalDetach/heldForPerson(message:)``).
    private var heldForPerson: String?
    /// Attached to the surface now.
    public var isAttached: Bool { attached }
    /// An attach is on its way (tests): ``reconnect()`` does nothing until it ends.
    var isAttaching: Bool { attaching }
    /// Has been attached once (a later attach is a reattach).
    private var everAttached = false
    /// Attaches in a row the Mac refused for their place (``placeRefused(_:)``).
    private var placeRefusals = 0
    /// The Mac's name, for the connecting placeholder.
    public var macName: String?

    /// `connecting` until the first attach, `reattaching` after a dropped
    /// link, `offline` while the Mac is gone (`setMacOffline`), `attached`
    /// while the screen mirrors the Mac's terminal.
    public var connectionState: TerminalConnectionState {
        // An ended terminal shows its last screen, not a spinner; a Mac that is
        // gone says so; a reattach that gave up (its line says to type to try
        // again) shows its last screen too.
        if attached || ended { return .attached }
        if macOffline { return .offline(mac: macName) }
        if let heldForPerson { return .disconnected(line: heldForPerson) }
        // Plain words: the transport's error (`lastError`) goes to the log only.
        if gaveUp { return .failed(message: Self.unreachableMessage(macName)) }
        return everAttached ? .reattaching(mac: macName) : .connecting(mac: macName)
    }

    /// The coordinator's word on the Mac (`LinkMachine.Phase.showsTerminalsOffline`).
    private var macOffline = false

    /// The Mac is offline or out of reach (true), or back (false). A
    /// detached session then says so instead of "Reattaching…" forever
    /// (termfix-r13 D4, T-LIFE-13); an attached one is unaffected.
    public func setMacOffline(_ offline: Bool) {
        guard offline != macOffline else { return }
        let before = connectionState
        macOffline = offline
        let after = connectionState
        if after != before, handler != nil, !ended { handler?(.connection(after)) }
        if offline { expireInput() }
    }

    /// `open` returns a client on a fresh `daemon` channel to the Mac;
    /// `openInput`, one on the link's input lane for keystrokes (nil: input
    /// shares the attach channel).
    /// `clientInfo`: `set-client-info` for the attach channel, sent with
    /// `identify` before each attach. With `device_kind` a phone or tablet,
    /// the Mac's daemon keeps the grid for a while after this phone's link
    /// drops, so a reattach finds it unchanged: the PTY is not resized away
    /// and back, and Codex does not rebuild (and truncate) its scrollback
    /// (termqa V2-5).
    public init(
        surface: Int,
        terminalID: String? = nil,
        tabResourceID: String? = nil,
        programName: String = "zsh",
        clientInfo: [String: String] = [:],
        clock: any Clock<Duration> = ContinuousClock(),
        open: @escaping @Sendable () async throws -> DaemonClient,
        openInput: (@Sendable () async throws -> DaemonClient)? = nil,
        fromKept: Bool = false,
        generation: String? = nil
    ) {
        self.surface = surface
        self.terminalID = terminalID
        self.tabResourceID = terminalID == nil ? tabResourceID : nil
        self.generation = generation
        self.fromKept = fromKept && (terminalID != nil || self.tabResourceID != nil)
        self.clock = clock
        instants = ClockInstants(clock)
        lineParser = DaemonTerminalEventParser(surface: surface)
        self.programName = programName
        self.clientInfo = clientInfo
        self.open = open
        self.openInput = openInput
    }

    public func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {
        if let kept = ahead {
            adoptAhead(kept, handler: handler)
            return
        }
        guard self.handler == nil else { return }
        self.handler = handler
        screenAtReset = false
        remoteRowsForScreen = nil
        handler(.connection(connectionState))
        Task { await attach() }
    }

    // MARK: Attach ahead (`TerminalAttachAhead`)

    /// Started ahead of its page (``startAhead(spoiled:)``) and not adopted yet: what the
    /// attach brought, kept for the page's `start`.
    private var ahead: TerminalAheadEvents?
    private var aheadSpoiled: (@MainActor () -> Void)?
    /// The size claim the page asked for while the session waited for it (a projection asks
    /// for none before it starts); applied when the page adopts it. A session starts claiming,
    /// as its page's `TerminalSizeClaimer` expects.
    private var aheadWantsClaim = true
    /// The page adopted an attach ahead whose grid (the Mac's) the reclaim hold keeps while
    /// the page's claim is answered; cleared when that hold ends.
    private var adoptedGridHeld = false
    /// Waiting for a page (tests).
    var isAhead: Bool { ahead != nil }

    /// A finger came down on this tab's row or card: attach now, before the page exists.
    /// No size is claimed (the page claims one when it shows; the projection claims none), so
    /// the Mac's pane is not resized for a tab nobody opened.
    public func startAhead(spoiled: @escaping @MainActor () -> Void) -> Bool {
        guard handler == nil, !ended else { return false }
        aheadWantsClaim = claimsSize
        setClaimsSize(false)
        ahead = TerminalAheadEvents()
        aheadSpoiled = spoiled
        log.notice("surface \(self.surface, privacy: .public): attaching ahead of its page")
        // `start`'s work, not `start` itself: `start` is the page's, and adopts what waits.
        handler = { [weak self] event in self?.keepAhead(event) }
        Task { await attach() }
        return true
    }

    private func keepAhead(_ event: TerminalSessionEvent) {
        guard ahead?.append(event) == true else { return }
        log.notice("surface \(self.surface, privacy: .public): attach ahead outgrew its bound, let go")
        guard let spoiled = aheadSpoiled else { return }
        aheadSpoiled = nil
        // Not from inside the event the session is handling.
        Task { @MainActor in spoiled() }
    }

    /// The page's `start` on a session started ahead: it gets what the attach brought, in
    /// order, then the events live. One that outgrew its bound attaches again for the page
    /// (one replay, with no hybrid resume from frames the page never saw).
    private func adoptAhead(_ kept: TerminalAheadEvents, handler: @escaping @MainActor (TerminalSessionEvent) -> Void) {
        ahead = nil
        aheadSpoiled = nil
        self.handler = handler
        screenAtReset = false
        remoteRowsForScreen = nil
        // The page's own claim now (its size, if it claims one, goes once it is attached).
        setClaimsSize(aheadWantsClaim)
        if kept.spoiled {
            log.notice("surface \(self.surface, privacy: .public): adopted after the attach ahead outgrew its bound: attaching again")
            hybridResume = nil
            handler(.connection(connectionState))
            if let client {
                // `channelEnded` attaches again once this channel has closed.
                resyncAfterClose = true
                Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "resync") }
            } else {
                reconnect()
            }
            return
        }
        log.notice("surface \(self.surface, privacy: .public): page adopted the attach ahead (\(kept.events.count, privacy: .public) events, \(kept.outputBytes, privacy: .public) bytes)")
        // The attach ahead kept its screen events as they came (``show(_:)`` holds nothing
        // while it waits), so the page takes them now as if they arrived now: through the
        // reclaim hold, with the page's claim on. A page that claims: the attach ahead claimed
        // none, so its replay is at the Mac's grid; that grid is held while the claim (queued
        // above) brings the phone's grid and its replay, so the page never lays out at the Mac's
        // width and then reflows. A grid that already is the phone's passes straight through.
        // The shell ended while it waited (its end is among them): no claim will bring
        // another grid, so its last screen goes as it is, with nothing held.
        let final = ended
        for event in kept.events {
            switch event {
            case .output, .hostGrid, .alternateScreen: if final { handler(event) } else { show(event) }
            default: handler(event)
            }
        }
        adoptedGridHeld = !final && reclaimHold.isHolding
        handler(.connection(connectionState))
    }

    public func send(_ bytes: Data) {
        guard !bytes.isEmpty else { return }
        lastKeyAt = TerminalOutputBurst.now()
        enqueueTyped(bytes, paste: nil)
    }

    /// When ``send(_:)`` last took a key (the screen's echo skips the burst hold).
    public private(set) var lastKeyAt: TimeInterval?

    /// The composer's Send as one `send {surface, text, paste:true,
    /// submit:true}`, in order with the keys queued before it: the daemon
    /// brackets the draft by the terminal's own mode 2004 (the mirror's may
    /// be lost after a replay) and writes Return in the same request.
    /// False against a daemon that does not list `send-expect-agent-v1`, or
    /// before the first attach said which daemon this is.
    public func sendPasteAndSubmit(_ text: String, notSent: @escaping @MainActor () -> Void) -> Bool {
        guard pasteSubmit, !text.isEmpty else { return false }
        let id = nextPaste
        nextPaste += 1
        pasteNotSent[id] = notSent
        enqueueTyped(Data(text.utf8), paste: id)
        return true
    }

    /// Tells the screen a composer paste was not sent (once).
    private func pasteWasNotSent(_ id: Int?) {
        guard let id, let notSent = pasteNotSent.removeValue(forKey: id) else { return }
        notSent()
    }

    private func enqueueTyped(_ bytes: Data, paste: Int?) {
        // A reattach that gave up, or a view someone disconnected: typing tries again (the
        // composer line says so).
        if heldForPerson != nil { takeBackFromHold() }
        if gaveUp { reconnect() }
        if refusingInput, !attached {
            log.notice("surface \(self.surface, privacy: .public): \(bytes.count, privacy: .public) typed bytes refused (earlier keys were already dropped)")
            handler?(.inputNotSent(bytes: bytes.count))
            pasteWasNotSent(paste)
            return
        }
        input.append((bytes, now(), !takesKeys, true, nil, paste))
        if !takesKeys, input.reduce(0, { $0 + $1.bytes.count }) > Self.inputHoldBytes {
            dropDetachedInput(reason: "more than \(Self.inputHoldBytes) bytes waited for the terminal")
            return
        }
        if takesKeys {
            scheduleInputDrain()
            noteInteraction()
        } else {
            // Dropped once they are too old to send, not at the reattach:
            // the screen says so while the person still remembers typing.
            let limit = Self.inputHoldLimit
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(limit))
                self?.expireInput()
            }
        }
    }

    /// A reply the terminal wrote by itself (a cursor or device report, a
    /// focus or mouse report): sent only while attached. Held through an
    /// outage it would be stale, and its drop is no key the person typed, so
    /// it is never queued for a reattach, never refused and never makes the
    /// "Keys typed while your Mac was unreachable" notice (Leo, 2026-11-12:
    /// "thjs chatters too often with connectivity").
    public func sendReply(_ bytes: Data) {
        guard !bytes.isEmpty, attached, !refusingInput else { return }
        input.append((bytes, now(), false, false, nil, nil))
        scheduleInputDrain()
    }

    /// The terminal is unreachable: every key still queued now waits for a
    /// detached terminal, from when it was typed.
    private func markInputDetached() {
        // A reply waiting to go is stale once the link drops: never sent
        // after a reattach (the screen is replayed by then).
        input = input.filter(\.typed).map { ($0.bytes, $0.at, true, true, $0.key, $0.paste) }
        guard !input.isEmpty else { return }
        let limit = Self.inputHoldLimit
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(limit))
            self?.expireInput()
        }
    }

    /// Keys that waited for a detached terminal longer than
    /// `inputHoldLimit`: all queued keys are dropped (never only the oldest:
    /// the rest of a command must not run alone), input is refused until the
    /// next attach, and the screen is told. Keys typed while attached (a
    /// slow but live link) never expire here.
    private func expireInput() {
        let cutoff = now() - Self.inputHoldLimit
        guard input.contains(where: { $0.detached && $0.at <= cutoff }) else { return }
        dropDetachedInput(reason: "the terminal was unreachable for longer than \(Self.inputHoldLimit) s")
    }

    /// Drops every queued key, refuses input until the next attach, and tells the screen.
    private func dropDetachedInput(reason: String) {
        let bytes = input.reduce(0) { $0 + ($1.typed ? $1.bytes.count : 0) }
        let pastes = input.compactMap(\.paste)
        input.removeAll()
        // Only terminal replies were waiting: nothing the person typed was
        // lost, so typing goes on and the screen says nothing.
        guard bytes > 0 else { return }
        if !attached { refusingInput = true }
        log.notice("surface \(self.surface, privacy: .public): \(bytes, privacy: .public) typed bytes dropped (\(reason, privacy: .public))")
        handler?(.inputNotSent(bytes: bytes))
        pastes.forEach(pasteWasNotSent)
    }

    public func resize(columns: Int, rows: Int) {
        guard columns > 0, rows > 0 else { return }
        // Hidden: remembered for when the terminal is shown, never sent
        // (it would make the Mac's pane the phone's size again).
        guard claimsSize else {
            lastSize = (columns, rows)
            pendingSize = (columns, rows)
            return
        }
        // A no-op resize never reaches the Mac (each one makes it reset the
        // mirror and replay, and an inline TUI redraw its whole transcript).
        if attached, let last = lastSize, last.columns == columns, last.rows == rows { return }
        log.notice("surface \(self.surface, privacy: .public): resize to \(columns, privacy: .public)x\(rows, privacy: .public)")
        lastSize = (columns, rows)
        if attached {
            enqueue(.size(columns: columns, rows: rows))
        } else {
            pendingSize = (columns, rows)
        }
    }

    /// The terminal is on screen in the foreground app (true), or it left
    /// (false: another tab, the grid, a sheet over it, the app in the
    /// background). Leaving releases the phone's size on the Mac at once, so
    /// the Mac's pane gets its own size back; coming back claims the last
    /// size again.
    /// This session only draws a preview of its terminal (`TerminalPreviewCapture`): it never
    /// claims a size, whatever asks, so the Mac's terminal is never resized for a card. Before
    /// ``start(_:)``.
    public func makePreviewOnly() {
        previewOnly = true
        setClaimsSize(false)
    }

    public private(set) var previewOnly = false
    /// Sizes this session sent the Mac (`attach-surface` with a size, `resize-surface`).
    public private(set) var sizesSent = 0

    public func setClaimsSize(_ claims: Bool) {
        let claims = claims && !previewOnly
        // Waiting for its page: nothing is claimed; the page's wish applies when it adopts it.
        if ahead != nil {
            aheadWantsClaim = claims
            return
        }
        guard claims != claimsSize else { return }
        claimsSize = claims
        claimGeneration &+= 1
        outbox.removeAll { if case .size = $0 { true } else { false } }
        if claims {
            macKeepsGrid = false
            if attached, let size = lastSize {
                log.notice("surface \(self.surface, privacy: .public): shown again, claiming \(size.columns, privacy: .public)x\(size.rows, privacy: .public)")
                enqueue(.size(columns: size.columns, rows: size.rows))
            }
            settleReclaimHold()
            armLiveness()
        } else {
            reclaimDeadline?.cancel()
            reclaimDeadline = nil
            stopLeaseRefresh()
            stopLiveness()
            if attached, sizeClaimed {
                log.notice("surface \(self.surface, privacy: .public): left the screen, releasing its size")
                releaseNow()
            }
            sizeClaimed = false
        }
    }

    public func stop() {
        ahead = nil
        aheadSpoiled = nil
        adoptedGridHeld = false
        eventTask?.cancel()
        eventTask = nil
        inbox?.close()
        inbox = nil
        outputPaused = false
        handler = nil
        reclaimDeadline?.cancel()
        reclaimDeadline = nil
        reclaimHold = TerminalReclaimHold()
        stopLeaseRefresh()
        // The Mac drops this attach (a tab cooled out of the warm set, or
        // gone). The size is released first and answered, so the Mac never
        // reads the close as a dropped link (which holds its grid for 30 s).
        if let client {
            // A claimed size, or a release still waiting behind another request.
            let release = attached && (sizeClaimed || releasesInFlight > 0
                || outbox.contains { if case .release = $0 { true } else { false } })
            let surface = surface
            Task {
                if release {
                    _ = try? await Self.within(.seconds(2)) {
                        try await client.request("release-surface-size", params: ["surface": surface])
                    }
                }
                await client.close()
            }
        }
        sizeClaimed = false
        attached = false
        client = nil
        if let old = replacing {
            replacing = nil
            Task { await old.close() }
        }
        dropInputLane()
        outbox.removeAll()
        input.removeAll()
        pasteNotSent.removeAll()
        tailProbe?.cancel()
        tailProbe = nil
        autoReattach?.cancel()
        autoReattach = nil
        autoReattaching = false
        heldForPerson = nil
        quickDrops = 0
        attachedAt = nil
        stopLiveness()
        inputUnansweredSince = nil
    }

    /// The person's Retry (the composer line's, a page menu's): attach now. Aziz, 2026-12-04: a tab
    /// said "Connecting to <Mac>… · Retry" and a tap changed nothing. An attach waiting on a link
    /// that stopped carrying data (its path roamed and died) hears no reply until each request's
    /// 15 s deadline, and ``reconnect()`` is a no-op while it waits. Retry drops that attach (its
    /// channel closes, so its requests fail now), attaches at once, and asks the link to prove
    /// itself (``onLinkSuspect``), so a dead link is redialed instead of reused.
    public func retryNow() {
        guard handler != nil, !attached, !ended else { return }
        if heldForPerson != nil { takeBackFromHold(); return }
        onLinkSuspect?()
        guard attaching else { reconnect(); return }
        log.notice("surface \(self.surface, privacy: .public): Retry while attaching: dropping the waiting attach")
        attachSuperseded = true
        attachRetries = 0
        quickDrops = 0
        if let client { self.client = nil; Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "retry") } }
    }

    /// Attaches again after a dropped link. A no-op while attached or
    /// attaching, before `start`, and after the surface ended.
    ///
    /// A view someone disconnected on purpose (``heldForPerson``) stays as it is: a new link
    /// (app wake, transport switch) does not take it back, only the person does.
    public func reconnect() {
        // A caller's event (a new link, a key after giving up, Retry, the list naming the tab):
        // earlier quick drops no longer slow the next self-reattach.
        quickDrops = 0
        attachAgain()
    }

    /// ``reconnect()`` for the session's own retries: keeps the count of quick drops.
    private func attachAgain() {
        guard handler != nil, !attached, !attaching, !ended, heldForPerson == nil else { return }
        if gaveUp {
            // A fresh round of retries, from the shortest delay.
            gaveUp = false
            attachRetries = 0
        }
        handler?(.connection(connectionState))
        Task { await attach() }
    }

    /// The Mac's list named this tab: `terminalID` is the terminal it shows there (nil: the list
    /// gives none, and names the tab by `tabResourceID` when it has one). The end of ``fromKept``.
    public func listed(terminalID listed: String?, tabResourceID tab: String? = nil, generation run: String? = nil) {
        guard fromKept else { return }
        fromKept = false
        terminalID = listed
        tabResourceID = listed == nil ? tab : nil
        generation = run
        guard waitsForList else { return }
        waitsForList = false
        log.notice("surface \(self.surface, privacy: .public): the list names the tab: attaching")
        reconnect()
    }

    /// The Mac did not say the kept terminal is on this surface: nothing is attached. The session
    /// waits, as a tab does before its list, for the list to name it.
    private func keptNotConfirmed(_ client: DaemonClient, _ answer: Resolved) {
        waitsForList = true
        attachRetries = 0
        self.client = nil
        Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "kept terminal not confirmed") }
        log.notice("surface \(self.surface, privacy: .public): kept terminal \(self.terminalID ?? self.tabResourceID ?? "-", privacy: .public) not confirmed here (\(String(describing: answer), privacy: .public)): waiting for the list")
        onKeptStale?()
        if handler != nil, !ended { handler?(.connection(connectionState)) }
    }

    /// Where the terminal is now, asked by its durable id before a reattach.
    enum Resolved: Equatable {
        case surface(Int)
        /// The Mac has no such terminal (closed).
        case gone
        /// The terminal's process exited (or it was tombstoned) while no
        /// surface shows it: say so at once instead of retrying (PR #22555 review).
        case exited(code: Int?)
        /// Known but on no surface yet (a daemon still adopting its terminal
        /// hosts after a restart): try again later.
        case notYet
        /// The daemon cannot say (an older one, or a failed request). A Mac that checks the place
        /// of an attach (`attach-identity-v1`) is sent it and refuses a stale number; only a Mac
        /// older than that is attached by number.
        case unknown
    }

    /// What `resolve-terminal` is asked with: the terminal's id, else the tab's.
    nonisolated static func resolveParams(terminalID: String?, tabResourceID: String?) -> [String: String]? {
        if let terminalID { return ["terminal_id": terminalID] }
        return tabResourceID.map { ["tab": $0] }
    }

    static func resolved(_ reply: Data) -> Resolved {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return .unknown }
        if object["ok"] as? Bool == false || object["error"] != nil {
            let error = (object["error"] as? String) ?? ""
            return error.contains("terminal_not_found") ? .gone : .unknown
        }
        let data = object["data"] as? [String: Any] ?? object
        if let surface = data["surface"] as? Int { return .surface(surface) }
        if let lifecycle = data["lifecycle"] as? String, lifecycle == "exited" || lifecycle == "tombstoned" {
            return .exited(code: (data["exit"] as? [String: Any])?["code"] as? Int)
        }
        return data.keys.contains("surface") ? .notYet : .unknown
    }

    /// The daemon run a `resolve-terminal` answer is from (`generation`), when it says.
    static func generation(in reply: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return nil }
        return (object["data"] as? [String: Any] ?? object)["generation"] as? String
    }

    /// `attach-surface` refused the place it was sent with: the number is from another run of the
    /// Mac's daemon, or it names another terminal now (cmux-tui `server/cmd_attach.rs`).
    nonisolated static func placeRefused(_ error: String) -> Bool {
        error.contains("attachment_generation_mismatch") || error.contains("attachment_terminal_mismatch")
    }

    /// What the Mac said of where the terminal is (``place(of:on:)``).
    private enum Placed {
        /// On ``surface`` (adopted, with its run, when it moved).
        case confirmed
        /// The Mac cannot say.
        case cannotSay
        /// This attach is over: the terminal is gone, or the channel is no longer this session's.
        case ended
    }

    /// Asks the Mac where the terminal is by its durable id and follows it: a daemon that
    /// restarted numbers its surfaces again, and the old number may now name another terminal.
    private func place(of terminalID: String, on client: DaemonClient) async throws -> Placed {
        try await place(terminalID: terminalID, tabResourceID: nil, on: client)
    }

    /// ``place(of:on:)`` by the terminal's id, or by the tab's when the Mac's list names no
    /// terminal for it (``resolveParams(terminalID:tabResourceID:)``).
    private func place(terminalID: String?, tabResourceID: String?, on client: DaemonClient) async throws -> Placed {
        guard let named = Self.resolveParams(terminalID: terminalID, tabResourceID: tabResourceID) else { return .cannotSay }
        let reply = try await client.request("resolve-terminal", params: named)
        guard self.client === client else { return .ended }
        switch Self.resolved(reply) {
        case .surface(let now):
            if now != surface {
                log.notice("surface \(self.surface, privacy: .public): terminal \(self.terminalID ?? self.tabResourceID ?? "-", privacy: .public) is now surface \(now, privacy: .public)")
                surface = now
                lineParser = DaemonTerminalEventParser(surface: now)
            }
            if let run = Self.generation(in: reply) { generation = run }
            return .confirmed
        case .exited(let code):
            terminalGone(exitCode: code, exited: true)
            return .ended
        case .gone where attachRetries + 1 >= reattachBackoff.count:
            terminalGone()
            return .ended
        case .gone:
            // Right after the Mac app or its daemon restarts, a terminal
            // can be missing from the registry for a moment: only a
            // terminal still missing after the retries is gone.
            throw LinkError(code: "attach", message: "terminal_not_found")
        case .notYet:
            // Into the reattach backoff, keeping the last frame.
            throw LinkError(code: "attach", message: "the terminal is not on a surface yet")
        case .unknown:
            return .cannotSay
        }
    }

    /// This attach's channel closes and the next attach starts as it ends (the `defer` of
    /// ``attach()``), with no backoff: the place it attaches is one the Mac just named.
    private func attachAgainNow(_ client: DaemonClient, reason: String) {
        heldEvents = nil
        self.client = nil
        Task { await client.close(code: DaemonClient.reattachCloseCode, reason: reason) }
        attachSuperseded = true
    }

    /// The terminal is no longer on the Mac: say so and stop, never wait
    /// "Reattaching…" forever.
    private func terminalGone(exitCode: Int? = nil, exited: Bool = false) {
        guard handler != nil, !ended else { return }
        ended = true
        attached = false
        log.notice("surface \(self.surface, privacy: .public): terminal \(self.terminalID ?? "-", privacy: .public) is no longer on the Mac (exited=\(exited, privacy: .public))")
        if let client { self.client = nil; Task { await client.close() } }
        handBackQueuedInput()
        // What was held goes first, in stream order; the end is said in the page's top toast
        // ("Process exited", "This terminal is no longer open on the Mac"), never in the terminal.
        releaseReclaimHold()
        handler?(.connection(.attached))
        handler?(exited ? .exited(code: Int32(clamping: exitCode ?? 0)) : .closedOnMac)
    }

    // MARK: Shared sizing

    /// The person typed, pasted or tapped the terminal: tells the Mac this
    /// view is the active one (`note-size-activity`), at most once per
    /// ``activityNoteInterval`` and only while it does not set the grid
    /// already. A no-op against a daemon without shared sizing.
    public func noteInteraction() {
        guard attached, sharedSizing, claimsSize, let client, !sizing.selfIsOwner else { return }
        let at = now()
        if let last = lastActivityNote, at - last < Self.activityNoteInterval { return }
        lastActivityNote = at
        let surface = surface
        Task {
            if let reply = try? await client.request("note-size-activity", params: ["surface": surface]),
               let error = Self.error(in: reply) {
                log.error("note-size-activity failed: \(error, privacy: .public)")
            }
        }
    }

    public var clearsHistory: Bool { true }

    /// The Mac's Clear Screen and Scrollback (`TerminalHandlers` "terminal.clear", the page
    /// menu's path: no fallback key): `clear-history {surface}` on the attach channel. The
    /// daemon erases the shell's rows above the prompt and the retained history, and every
    /// attached view, this one too, gets the same erase in its output. A full-screen app is
    /// left untouched, as on the Mac.
    public func clearHistory() async throws {
        guard attached, let client else { throw LinkError(code: "no-link", message: "Not connected to the Mac") }
        let surface = surface
        let reply = try await client.request("clear-history", params: ["surface": surface])
        if let error = Self.error(in: reply) {
            log.error("surface \(surface, privacy: .public): clear-history refused: \(error, privacy: .public)")
            throw LinkError(code: "clear-history", message: error)
        }
    }

    /// The reader scrolled up to the mirror's oldest row and the Mac has
    /// older ones (``historyRowsOmitted``): a second attach with
    /// ``historyChunkRows`` more rows of history (all of them when that many
    /// or fewer are left) replaces this one. The mirror resets and the
    /// screen keeps the reader's place (`TerminalReadingMark`), as for a
    /// reattach, but the connection stays attached throughout. One at a time;
    /// a no-op while a key is on its way (it must not be sent twice), and
    /// against a daemon without `attach-replay-history-rows-v1`.
    /// Returns whether the fetch was sent (its reset and replay follow).
    @discardableResult
    public func loadOlderHistory() -> Bool { loadOlderHistory(holding: 0) }

    /// `held`: the history rows the screen holds now. The allowance is counted from the
    /// terminal's end, which moved on by every row written since this attach: the fetch asks
    /// for the rows held and ``historyChunkRows`` more, so it always reaches above them.
    @discardableResult
    public func loadOlderHistory(holding held: Int) -> Bool { loadOlderHistory(holding: held, wanting: 0) }

    /// The most chunks one fetch asks for (a replay holds every row asked for, so far).
    static let maxFetchChunks = 3

    /// `more`: rows the reader's gesture takes the page above the oldest row held before this
    /// fetch is in. The fetch brings them in one replay, in whole ``historyChunkRows`` (at most
    /// ``maxFetchChunks``): one chunk at a time, a reader flicking up was at the oldest row
    /// again before the next chunk came.
    @discardableResult
    public func loadOlderHistory(holding held: Int, wanting more: Int) -> Bool {
        guard attached, !attaching, replacing == nil, tailReplay, historyRowsOmitted > 0,
              let allowance = historyAllowance, inputInFlight == 0, let client else { return false }
        let chunks = min(Self.maxFetchChunks, max(1, (more + Self.historyChunkRows - 1) / Self.historyChunkRows))
        let rows = chunks * Self.historyChunkRows
        historyAllowance = historyRowsOmitted <= rows ? nil : max(allowance, held) + rows
        log.notice("surface \(self.surface, privacy: .public): older history asked (\(self.historyRowsOmitted, privacy: .public) rows on the Mac, next allowance \(self.historyAllowance.map(String.init) ?? "all", privacy: .public))")
        replacing = client
        Task { await attach() }
        return true
    }

    /// The most history ``requestHistoryRows(_:)`` asks for ahead of time.
    static let maxRequestedHistoryRows = 5 * historyChunkRows

    /// A tab back from the warm set will put its reader back `rows` rows above
    /// the end: the next attach asks for that much history, in whole
    /// ``historyChunkRows`` (up to ``maxRequestedHistoryRows``), so the first
    /// replay holds the reader's rows instead of the screen alone and a
    /// second fetch.
    public func requestHistoryRows(_ rows: Int) {
        guard let allowance = historyAllowance, rows > allowance else { return }
        let chunks = (rows + Self.historyChunkRows - 1) / Self.historyChunkRows
        historyAllowance = max(allowance, min(Self.maxRequestedHistoryRows, chunks * Self.historyChunkRows))
    }

    /// The size state and own participant of an attach reply (shared sizing).
    nonisolated static func attachSizing(_ reply: Data) -> (TerminalSizeState?, String?) {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let data = object["data"] as? [String: Any] else { return (nil, nil) }
        return (TerminalSizeState.decode(data["size_state"]), data["participant"] as? String)
    }

    #if DEBUG
    /// The terminal latency bench traces this session: its keys, its output and its screen
    /// (`TerminalLatencyTrace`, a run with `-CmuxMobileLatencyTrace`).
    public func traceLatency() {
        TerminalLatencyTrace.shared.trace(session: self, channel: client)
    }

    /// The grid this view last asked the Mac for (the bench's resize phase).
    public var benchLastSize: (columns: Int, rows: Int)? { lastSize }

    /// The bench's reattach: closes the attach channel as a dropped one would end, and attaches
    /// again at once (no backoff), so the reattach's own requests and replay are what it times.
    public func benchDropAttachChannel() {
        guard let client else { return }
        resyncAfterClose = true
        Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "bench") }
    }
    #endif

    // MARK: Attach

    private func attach() async {
        // A kept terminal the Mac did not confirm attaches only once the list names its tab.
        guard !attaching, !waitsForList else { return }
        // Whoever attaches now (a new link, Retry, a key) supersedes a pending self-reattach.
        autoReattach?.cancel()
        autoReattach = nil
        attaching = true
        defer {
            attaching = false
            // Retry dropped this attach (``retryNow()``): the next one starts now.
            if attachSuperseded {
                attachSuperseded = false
                if handler != nil, !attached, !ended { Task { await attach() } }
            }
        }
        do {
            let client = try await open()
            guard handler != nil else { return }
            guard !attachSuperseded else { Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "superseded") }; return }
            self.client = client
            #if DEBUG
            TerminalLatencyTrace.shared.attached(session: self, channel: client)
            #endif
            await client.start()
            // The Mac named this surface for the terminal on this channel (`resolve-terminal`).
            var confirmed = false
            // It was asked, whatever it said.
            var asked = false
            // A reattach (or a retry) first asks where the terminal is: a Mac
            // daemon that restarted numbers its surfaces again, and the old
            // number may now name another terminal (defect 2 of
            // verify/transport-verify-20261019.md).
            if fromKept, let kept = Self.resolveParams(terminalID: terminalID, tabResourceID: tabResourceID) {
                // Made from what the phone kept, before the list: the Mac says where that terminal
                // is, and only "on this surface" attaches. Moved, gone, exited, not yet on a
                // surface, or a daemon that cannot say: the list decides, as it did before.
                // Asked by the terminal's id, else by the tab's (kept from a list that names no terminal).
                let reply = try await client.request("resolve-terminal", params: kept)
                guard self.client === client else { return }
                // The list named the tab while the Mac answered: the attach below is the list's.
                if fromKept {
                    let answer = Self.resolved(reply)
                    guard answer == .surface(surface) else {
                        keptNotConfirmed(client, answer)
                        return
                    }
                    if let run = Self.generation(in: reply) { generation = run }
                    confirmed = true
                }
            } else if terminalID != nil || tabResourceID != nil, everAttached || attachRetries > 0 {
                // By the terminal's id, else by the tab (a list that names no terminal; a daemon
                // without `terminal-by-tab-v1` refuses the field: the Mac cannot say, attach by number).
                asked = true
                switch try await place(terminalID: terminalID, tabResourceID: tabResourceID, on: client) {
                case .ended: return
                case .confirmed: confirmed = true
                case .cannotSay: break
                }
            }
            let events = client.events
            eventTask?.cancel()
            inbox?.close()
            // Event lines are decoded off the main actor and reach it in
            // batches, one main-queue hop per batch (DaemonTerminalInbox).
            let inbox = DaemonTerminalInbox { [weak self] batch in
                MainActor.assumeIsolated {
                    guard let self, self.client === client else { return }
                    // Until the Mac confirms the attach, its events wait: the
                    // mirror is reset only for an attach that succeeded.
                    if self.heldEvents != nil {
                        self.heldEvents?.append(contentsOf: batch)
                        return
                    }
                    for event in batch { self.apply(event) }
                }
            }
            inbox.setPaused(outputPaused)
            self.inbox = inbox
            let surface = surface
            let resumeFrom = hybridWanted ? hybridResume : nil
            let resumeAlternate = resumeFrom != nil && isAlternateScreen
            #if DEBUG
            let traceChannel = ObjectIdentifier(client)
            #endif
            eventTask = Task.detached { [weak self] in
                var parser = DaemonTerminalEventParser(surface: surface, hybridResume: resumeFrom, alternate: resumeAlternate)
                for await line in events {
                    let parsed = parser.parse(line)
                    #if DEBUG
                    if TerminalLatencyTrace.shared.isWatched(traceChannel) {
                        for case .output(let data) in parsed { TerminalLatencyTrace.hit(.parsed, data: data) }
                    }
                    #endif
                    await inbox.push(parsed)
                }
                // After the batches already queued (the main queue is FIFO).
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated { self?.channelEnded(client) }
                }
            }
            attachedWithSize = nil
            attachAnswerPending = false
            sizeClaimed = false
            // One write: the client info (it opts into the size lease) and identify.
            var info: [String: Any] = clientInfo
            info["capabilities"] = Self.capabilities(agentCLIHybrid: hybridWanted)
            let setup = await client.requests(
                [(cmd: "set-client-info", params: info), (cmd: "identify", params: [:])]
            )
            let identify = try? setup.last?.get()
            // Hidden: attach without a size, so the attach claims none.
            let initialSize = claimsSize && (identify.map(Self.acceptsInitialSize) ?? false)
            shortLease = identify.map { Self.lists(Self.shortSizeLeaseCapability, $0) } ?? false
            leased = shortLease || (identify.map { Self.lists(Self.sizeLeaseCapability, $0) } ?? false)
            sharedSizing = identify.map { Self.lists(Self.sharedSizingCapability, $0) } ?? false
            sendKeys = identify.map { Self.lists(Self.sendKeyCapability, $0) } ?? false
            // A daemon that does not list the hybrid stream would refuse a resume's fields
            // (one older than it, or one this phone reached after a Mac update rolled back).
            let hybridResumable = identify.map { Self.lists(Self.agentCLIHybridCapability, $0) } ?? false
            tailReplay = identify.map { Self.lists(Self.replayHistoryRowsCapability, $0) } ?? false
            pasteSubmit = identify.map { Self.lists(Self.pasteSubmitCapability, $0) } ?? false
            // A Mac that checks the place of an attach (`attach-identity-v1`) is sent it with every
            // attach: the run of its daemon the number is from, and the terminal the number named.
            // A number from before a daemon restart is then refused, never attached to whatever
            // holds it now. `term_…` is the id the Mac compares; a host id is not sent.
            let fences = (identify.map { Self.lists(Self.attachIdentityCapability, $0) } ?? false)
                && (terminalID?.hasPrefix("term_") ?? false)
            if fences, let terminalID, generation == nil, !confirmed {
                // Nothing says which run this number is from (a list that named none): the Mac
                // says where the terminal is, by its id. Never the bare number.
                let opened = self.surface
                let said: Placed
                if asked { said = .cannotSay } else { said = try await place(of: terminalID, on: client) }
                switch said {
                case .ended: return
                case .confirmed: break
                case .cannotSay: throw LinkError(code: "attach", message: "the Mac did not say where the terminal is")
                }
                // The channel's reader was made for the old number: attach on a new one.
                if self.surface != opened { attachAgainNow(client, reason: "the terminal moved"); return }
            }
            let fence: (generation: String, terminal: String)? = fences
                ? generation.flatMap { run in terminalID.map { (run, $0) } } : nil
            // `attach-surface` with this view's size (if any) and history
            // allowance. A lane that refuses the allowance (a Mac app older
            // than its daemon) gets the same attach without it.
            func attachSurface(_ size: (columns: Int, rows: Int)?) async throws -> Data {
                // Each request gets its own literal: a dictionary sent to the
                // client actor is never touched again here (Swift 6 regions).
                func send(historyRows: Int?) async throws -> Data {
                    // Settings → Transport → Agent CLI Screen Changes: a reattach resumes
                    // the hybrid stream from the frame this mirror drew.
                    var params: [String: Any] = ["surface": surface]
                    if hybridWanted, hybridResumable, let resume = hybridResume {
                        params["hybrid_stream"] = resume.stream
                        params["hybrid_frame"] = resume.frame
                    }
                    if let size {
                        assert(!previewOnly, "a preview session never sends a size")
                        params["cols"] = size.columns
                        params["rows"] = size.rows
                        sizesSent += 1
                    }
                    if let historyRows { params["replay_history_rows"] = historyRows }
                    if let fence {
                        params["expected_generation"] = fence.generation
                        params["expected_terminal_id"] = fence.terminal
                    }
                    return try await client.request("attach-surface", params: params)
                }
                guard tailReplay, let rows = historyAllowance else { return try await send(historyRows: nil) }
                let reply = try await send(historyRows: rows)
                guard let error = Self.error(in: reply), error.contains("replay_history_rows") else { return reply }
                tailReplay = false
                return try await send(historyRows: nil)
            }
            sizing.clear()
            lastActivityNote = nil
            // The mirror is not reset yet: a reattach that fails (a Mac host
            // that just restarted answers "unknown surface" for a moment) keeps
            // the last frame on screen under the reconnecting badge, instead
            // of a blank screen with an error line (termqa D3). The replay's
            // events wait in `heldEvents` until the attach is confirmed.
            heldEvents = []
            // With the size in the attach the Mac builds the replay at that size
            // once; attached first and resized after, it reset the mirror and
            // replayed the whole history a second time (user report 2026-10-14).
            var reply: Data
            if initialSize, everAttached, let size = lastSize ?? pendingSize, let overruled,
               overruled.asked.columns == size.columns, overruled.asked.rows == size.rows,
               overruled.mac.columns <= size.columns, overruled.mac.rows <= size.rows {
                // The Mac kept its own size for this request last time, and it
                // fits in this phone's grid: attach at that size (no PTY
                // resize), and do not ask again. A larger Mac grid is never
                // claimed: the phone renders into its own grid, so the daemon
                // must know the phone's real size (a wider PTY overprinted
                // and cut every row, 2026-10-23).
                log.notice("surface \(self.surface, privacy: .public): reattach at the Mac's \(overruled.mac.columns, privacy: .public)x\(overruled.mac.rows, privacy: .public) (asked \(size.columns, privacy: .public)x\(size.rows, privacy: .public) was overruled)")
                reply = try await attachSurface((overruled.mac.columns, overruled.mac.rows))
                if let error = Self.error(in: reply), !Self.placeRefused(error) {
                    reply = try await attachSurface(nil)
                } else {
                    attachedWithSize = size
                    lastClaimAt = .now
                }
            } else if initialSize, let size = lastSize ?? pendingSize {
                reply = try await attachSurface(size)
                if let error = Self.error(in: reply), !Self.placeRefused(error) {
                    // A policy that does not pass the size: attach without it.
                    reply = try await attachSurface(nil)
                } else {
                    // `lastSize` is not set back to `size`: a grid the page asked for while this
                    // attach was on its way (its settled layout) stays the one the session holds,
                    // and the check after the attach sends it. Set back, it never reached the Mac,
                    // and the lease renewals and later claims kept the attach's grid (Aziz,
                    // 2026-12-12: a tab's first open drew its app some rows short until a
                    // keyboard toggle).
                    attachedWithSize = size
                    lastClaimAt = .now
                }
            } else {
                reply = try await attachSurface(nil)
            }
            if let error = Self.error(in: reply) {
                guard Self.placeRefused(error), let terminalID else { throw LinkError(code: "attach", message: error) }
                guard self.client === client else { heldEvents = nil; return }
                // The Mac's daemon restarted since the list this tab was opened from (or the
                // number names another terminal now): nothing was attached. The number is never
                // tried bare; the Mac says where the terminal is, by its id, and that is attached.
                log.notice("surface \(self.surface, privacy: .public): the Mac refused the place of terminal \(terminalID, privacy: .public) (\(error, privacy: .public)): asking where it is")
                placeRefusals += 1
                generation = nil
                heldEvents = nil
                switch try await place(of: terminalID, on: client) {
                case .ended: return
                case .cannotSay: throw LinkError(code: "attach", message: error)
                case .confirmed:
                    // Refused again at the place it just named: into the backoff, never a spin.
                    guard placeRefusals < 2 else { throw LinkError(code: "attach", message: error) }
                    attachAgainNow(client, reason: "the terminal moved")
                    return
                }
            }
            guard self.client === client else { heldEvents = nil; return }
            let (sizeState, participant) = Self.attachSizing(reply)
            sizing.apply(sizeState, selfParticipant: participant)
            noteHostGridOwner()
            logSizeState("attach")
            // The replay rebuilds the screen and scrollback. The reset also
            // tells the screen where the Mac's screen starts in its taller
            // mirror (TerminalRowShift).
            log.notice("surface \(self.surface, privacy: .public): mirror reset cause=\(self.everAttached ? "reattach" : "attach", privacy: .public) size=\(self.attachedWithSize.map { "\($0.columns)x\($0.rows)" } ?? "-", privacy: .public)")
            // The alternate screen is not touched here: the replay's
            // `vt-state` says its own final state before its rows (held or
            // still coming). Set to the primary screen first, a reattach to a
            // TUI left TUI mode and came back: the page showed the empty
            // primary screen with nothing held over it (termfix-r13 D2, `top`:
            // blank for ~170 ms, then half drawn).
            // Hidden and holding the Mac's grid, the reset and the replay
            // after it are held too: what was held before is superseded.
            // A resumed agent CLI stream (`agent-cli-hybrid-v1`) applies its first frame on
            // the screen this mirror holds: no reset, or the frame would draw on a blank one.
            let resumesHybrid = heldEvents?.contains { event in
                if case .hybridFrame(_, _, resumed: true) = event { return true }
                return false
            } ?? false
            macKeepsGrid = false
            // The replay's grid answers the size this attach carried. A grid the Mac keeps is
            // drawn at once (``keepsAttachAnswer``), not after the reclaim hold's wait: every
            // open waited 1.5 s there (terminal-speed 2026-12-04: attached in 0.6 s, first frame
            // at 2.2 s, the Mac answering 53x39 to the phone's 53x40).
            attachAnswerPending = claimsSize && attachedWithSize != nil
            if !resumesHybrid {
                hybridResume = nil
                reclaimHold.restart(alternate: isAlternateScreen)
                // An attach's own reset always reaches the screen: its replay is a new stream.
                screenAtReset = false
                show(.output(TerminalReclaimHold.reset))
            }
            let held = heldEvents ?? []
            heldEvents = nil
            for event in held { apply(event) }
            // The run of failed attaches ends here. An attach is no proof the channel holds:
            // drops of attaches that never held keep counting (`quickDrops`), read against
            // `attachedAt` at the drop (``scheduleAutoReattach(_:)``).
            attachRetries = 0
            attachedAt = instants.now()
            placeRefusals = 0
            // Keys held past the limit (the app was suspended) are dropped and said before
            // the screen hears `.attached`, which forgets a held composer send.
            expireInput()
            attached = true
            settleReclaimHold()
            refusingInput = false
            everAttached = true
            handler?(.connection(.attached))
            lastError = nil
            pendingSize = nil
            outbox.removeAll { if case .release = $0 { true } else { false } }
            if attachedWithSize != nil { sizeClaimed = true }
            // Hidden while the attach was out: the size it carried goes back.
            if !claimsSize, sizeClaimed {
                outbox.insert(.release, at: 0)
                sizeClaimed = false
            }
            if claimsSize, let size = lastSize, attachedWithSize.map({ $0.columns != size.columns || $0.rows != size.rows }) ?? true {
                outbox.removeAll { if case .size = $0 { true } else { false } }
                outbox.insert(.size(columns: size.columns, rows: size.rows), at: 0)
            }
            if sizeClaimed { startLeaseRefresh() }
            keepsInputLane = false
            if let old = replacing {
                // The new attach holds the screen and the size now: the old
                // one releases its size (the same size: no PTY resize) and
                // closes, so the Mac never reads it as a dropped link.
                replacing = nil
                let surface = surface
                Task {
                    _ = try? await Self.within(.seconds(2)) {
                        try await old.request("release-surface-size", params: ["surface": surface])
                    }
                    await old.close()
                }
            }
            autoReattaching = false
            drain()
            drainInput()
            openInputLane(for: client)
            armLiveness()
        } catch {
            heldEvents = nil
            lastError = Self.diagnostic(error)
            log.error("attach surface \(self.surface): \(String(describing: error), privacy: .public)")
            // Dropped by Retry: no backoff and no "Can't reach"; the next attach starts as this ends.
            if attachSuperseded { return }
            // A reply that never came: the link may carry nothing now. It proves itself before
            // the retries below reuse it.
            if (error as? LinkError)?.code == DaemonClient.replyTimeout { onLinkSuspect?() }
            if let old = replacing {
                // A failed fetch of older rows: the old attach no longer
                // feeds the screen, so this is a dropped link, retried below.
                replacing = nil
                attached = false
                Task { await old.close(code: DaemonClient.reattachCloseCode, reason: "dropped") }
                dropInputLane()
                stopLeaseRefresh()
                markInputDetached()
                draining = false
                if handler != nil, !ended { handler?(.connection(connectionState)) }
            }
            if fromKept, !everAttached, (error as? LinkError)?.code == "no-link" {
                // Made at launch, before the link: there is nothing to retry on. The link
                // reattaches every session when it serves (`LiveCoordinator.finishServing`).
                attachRetries = 0
                if let client = self.client { self.client = nil; Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "no link") } }
                if handler != nil, !ended { handler?(.connection(connectionState)) }
                return
            }
            if autoReattaching, (error as? LinkError)?.code == "no-link" {
                // A self-reattach found no link: the link is down, and its
                // return reattaches every session. Wait for it as before,
                // "Reattaching…", never into the retries' "Can't reach".
                autoReattaching = false
                attachRetries = 0
                if let client = self.client { self.client = nil; Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "no link") } }
                if handler != nil, !ended { handler?(.connection(connectionState)) }
                return
            }
            if attachRetries < reattachBackoff.count, handler != nil, !ended {
                // Keep the last frame and try again (bounded backoff). A first
                // attach too: a fresh session (a tab back from the warm set, a cold
                // launch) whose link blipped gave up at once and wrote the error
                // over its cached frame (Leo's phone on LTE, 2026-11-12).
                let delay = reattachBackoff[attachRetries]
                attachRetries += 1
                if let client = self.client { self.client = nil; Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "retry") } }
                let clock = clock
                Task { [weak self] in
                    try? await clock.sleep(for: .seconds(delay))
                    self?.attachAgain()
                }
                return
            }
            // The failed attach's channel closes now, not at the next reconnect.
            // This applies to the first attach too: Retry must not retain a daemon
            // client or event reader from the failed attempt.
            if let client = self.client { self.client = nil; Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "gave up") } }
            eventTask?.cancel()
            eventTask = nil
            inbox?.close()
            inbox = nil
            // Retries ran out. Nothing is written into the terminal: transport
            // words ("[daemon channel closed]") are not the Mac's output, and bytes
            // on the stream read as live content (the page dropped its cached
            // frame for them and saved the blank page over it). The state says
            // it instead: the composer's quiet line with Retry, and a keystroke
            // tries again.
            gaveUp = true
            handler?(.connection(connectionState))
        }
    }

    /// The channel ended. After `detached` that is the end; otherwise the
    /// session attaches again by itself (``scheduleAutoReattach(_:)``), or
    /// when a new link calls ``reconnect()``, whichever comes first.
    ///
    /// `keepingInputLane`: the channel was given up while the link carries data (the liveness
    /// check's verdict), so an open input lane stays and keys go on it meanwhile.
    private func channelEnded(_ client: DaemonClient, keepingInputLane: Bool = false) {
        guard self.client === client else { return }
        self.client = nil
        let keepLane = keepingInputLane && inputClient != nil
        if !keepLane { dropInputLane() }
        keepsInputLane = keepLane
        attached = false
        stopLeaseRefresh()
        if keepLane {
            // A terminal's own reply waiting to go is stale once the screen is replayed.
            input.removeAll { !$0.typed }
        } else {
            markInputDetached()
        }
        draining = false
        stopLiveness()
        guard handler != nil, !ended else { return }
        if resyncAfterClose {
            // An agent CLI frame failed: attach again at once, for a keyframe or bytes.
            resyncAfterClose = false
            attachAgain()
            return
        }
        handler?(.connection(connectionState))
        // Not only when a new link comes: the link may be fine (the daemon
        // closed this channel), and then nothing else would ever reattach.
        scheduleAutoReattach("attach channel ended")
    }

    /// One event line from the daemon channel, decoded on the main actor
    /// (tests; the attach stream decodes off the main actor).
    func handle(_ line: Data) {
        for event in lineParser.parse(line) { apply(event) }
    }

    private func apply(_ event: DaemonTerminalInbound) {
        switch event {
        case .output(let data):
            #if DEBUG
            if TerminalLatencyTrace.shared.isTraced(self) { TerminalLatencyTrace.hit(.main, data: data) }
            #endif
            if !tracedOutput {
                // A new tab's launch: its terminal's first output (the shell's prompt) is here.
                tracedOutput = true
                TabLaunchTrace.shared.mark(DaemonTree.tabID(surface: surface), "terminal_output")
            }
            show(.output(data))
        case .alternateScreen(let on):
            setAlternate(on)
        case .columns(let columns):
            // Told with the rows that follow on the same line.
            if reportedColumns != columns { hostGridChanged = true }
            reportedColumns = columns
        case .rows(let rows):
            if reportedRows != rows { hostGridChanged = true }
            reportedRows = rows
            if hostGridChanged, let columns = reportedColumns {
                hostGridChanged = false
                show(.hostGrid(columns: columns, rows: rows))
            }
            // The Mac answered a size other than the one asked for (another
            // view of this terminal, the Mac's own window, sets the grid): the
            // request was overruled. A reattach then keeps the Mac's size
            // instead of resizing its PTY to the phone's grid and back, which
            // made an inline TUI (Codex) redraw its whole transcript twice
            // over the link (termqa D4/D8).
            // Hidden, the phone asks for nothing: a grid then is not an answer.
            if attached, claimsSize, let asked = lastSize, let columns = reportedColumns,
               asked.columns != columns || asked.rows != rows {
                overruled = Overruled(asked: asked, mac: (columns, rows))
            } else if attached, let asked = lastSize, asked.columns == reportedColumns, asked.rows == rows {
                overruled = nil
            }
        case .historyRowsOmitted(let rows):
            historyRowsOmitted = rows
        case let .hybridFrame(stream, frame, _):
            hybridResume = (stream, frame)
        case .hybridFallback(let reason):
            // The screen may be behind the Mac's: never resume from it.
            hybridResume = nil
            hybridFallbacks += 1
            log.error("surface \(self.surface, privacy: .public): agent CLI frame not drawn (\(reason, privacy: .public)): \(self.hybridFallbacks < 2 ? "full resync" : "bytes mode", privacy: .public)")
            guard let client, !resyncAfterClose else { break }
            resyncAfterClose = true
            Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "resync") }
        case .resetMirror(let alternate):
            // A `resized` replay holds the whole history.
            historyRowsOmitted = 0
            log.notice("surface \(self.surface, privacy: .public): mirror reset cause=resized-event (rows \(self.reportedRows ?? -1, privacy: .public), last size asked \(self.lastSize.map { "\($0.columns)x\($0.rows)" } ?? "-", privacy: .public))")
            setAlternate(alternate)
            show(.output(TerminalReclaimHold.reset))
        case let .detached(reason, by):
            detached(reason: reason, by: by)
        case .streamFellBehind:
            // The daemon stopped this attach's stream (the phone fell behind): nothing
            // more comes on it, and it refuses this view's lease refreshes, so the Mac
            // pane went back to its own grid when the lease ran out while the page sat
            // on a frozen screen (T12). Attach again now with the same size; the
            // reattach close keeps the Mac's hold on the grid meanwhile.
            log.notice("surface \(self.surface, privacy: .public): the Mac's stream fell behind: attaching again")
            guard let client, !resyncAfterClose else { break }
            resyncAfterClose = true
            Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "overflow") }
        case .sameGridResize(let columns, let rows):
            log.notice("surface \(self.surface, privacy: .public): resized event at the mirrored grid \(columns, privacy: .public)x\(rows, privacy: .public): kept, no reset")
        case .sizeState(let state, let participant):
            sizing.apply(state, selfParticipant: participant)
            noteHostGridOwner()
            logSizeState("event")
            showHeldAnswer()
        }
    }

    /// The grid came before the size state that says whose it is, and is held as one nobody
    /// asked for: the state now names it as the answer to this page's claim, so it shows.
    private func showHeldAnswer() {
        guard claimsSize, reclaimHold.isHolding, let grid = reportedGrid, answersClaim(grid) else { return }
        log.notice("surface \(self.surface, privacy: .public): the grid held, \(grid.columns, privacy: .public)x\(grid.rows, privacy: .public), is the claim's answer: shown now")
        releaseReclaimHold(from: grid)
    }

    /// The Mac's sizing counted this phone's size and decided `grid`: the size state names it as
    /// the terminal's grid, with this view counting at the size it claims. That is the claim's
    /// answer, also when it is not the grid asked for (a Mac window with fewer rows than the
    /// phone's page answers 53x40 with 53x39), and no later one is coming. A page that waited
    /// for its own grid there waited out ``reclaimWait`` at every open, and then drew what it
    /// had held, the Mac's wide grid first (Aziz, 2026-12-15: a terminal opened 108 columns
    /// wide and then re-wrapped).
    private func answersClaim(_ grid: TerminalReclaimHold.Grid) -> Bool {
        guard claimsSize, let size = lastSize, let state = sizing.state, let own = sizing.selfParticipant,
              state.grid.cols == grid.columns, state.grid.rows == grid.rows,
              let row = state.participants.first(where: { $0.id == own }), row.counts,
              let viewport = row.viewport else { return false }
        return viewport.cols == size.columns && viewport.rows == size.rows
    }

    /// One line per size state (`pair termlog`): the grid, who sets it, and this view's size on it.
    private func logSizeState(_ source: String) {
        guard let state = sizing.state else { return }
        let own = sizing.selfParticipant.flatMap { id in state.participants.first { $0.id == id } }
        log.notice("surface \(self.surface, privacy: .public): size state (\(source, privacy: .public)) \(state.grid.cols, privacy: .public)x\(state.grid.rows, privacy: .public) \(state.reason, privacy: .public), \(state.participants.count, privacy: .public) views, this one \(own.map { "\($0.viewport?.label ?? "no size")\($0.counts ? "" : " not counting")" } ?? "absent", privacy: .public)\(self.sizing.selfIsOwner ? ", sets it" : "", privacy: .public)")
    }

    /// The screen is behind: stop reading output from the Mac until it
    /// catches up (the link's own flow control then holds the Mac back).
    public func setOutputPaused(_ paused: Bool) {
        outputPaused = paused
        inbox?.setPaused(paused)
    }

    /// What a terminal whose attach retries ran out says (the composer's
    /// notice and quiet line), never the transport's error text.
    nonisolated static func unreachableMessage(_ mac: String?) -> String {
        let name = mac.flatMap { $0.isEmpty ? nil : $0 } ?? "your Mac"
        return "Can't reach this terminal on \(name). Retry, or type to try again."
    }

    /// An event for the screen, through the reclaim hold: hidden, the Mac's
    /// own grid and what follows it wait there (`TerminalReclaimHold`).
    ///
    /// On screen too, the phone never draws a grid it did not ask for while
    /// its claim may still bring its own back: a grid other than the phone's
    /// (its lease ended over a slow link, a reattach replayed the Mac's grid,
    /// a claim not answered yet) starts the same hold, the phone claims its
    /// grid again at once, and the hold shows what it has only when the Mac
    /// keeps its grid past ``reclaimWait``.
    private func show(_ event: TerminalSessionEvent) {
        // Attached ahead of its page: kept as it came, past no hold (no page saw it). The page
        // that adopts it takes these through here (``adoptAhead``).
        if ahead != nil {
            handler?(event)
            return
        }
        var phoneGrid = lastSize.map { TerminalReclaimHold.Grid(columns: $0.columns, rows: $0.rows) }
        var claims = claimsSize
        var unwanted = false
        if case .hostGrid(let columns, let rows) = event, let asked = phoneGrid {
            let grid = TerminalReclaimHold.Grid(columns: columns, rows: rows)
            if asked != grid, answersClaim(grid) {
                // What the claim brings is this grid, not the one asked for: nothing waits for another.
                log.notice("surface \(self.surface, privacy: .public): the Mac answered \(asked.columns, privacy: .public)x\(asked.rows, privacy: .public) with \(columns, privacy: .public)x\(rows, privacy: .public): the claim's answer, shown at once")
                phoneGrid = grid
            }
        }
        if case .hostGrid(let columns, let rows) = event, let phoneGrid {
            let grid = TerminalReclaimHold.Grid(columns: columns, rows: rows)
            if phoneGrid == grid {
                macKeepsGrid = false
            } else if claimsSize, !macKeepsGrid, !reclaimHold.isHolding, client != nil {
                if keepsAttachAnswer() {
                    // The Mac answered this attach's size with a grid it keeps: shown now.
                    log.notice("surface \(self.surface, privacy: .public): the attach was answered with the Mac's \(columns, privacy: .public)x\(rows, privacy: .public), which it keeps: shown at once")
                    macKeepsGrid = true
                } else {
                    // Held as if hidden: the claim below answers it. Only with
                    // a channel (attached, or replaying an attach that then
                    // settles the hold): nothing else could end the hold.
                    claims = false
                    unwanted = true
                }
            }
            attachAnswerPending = false
        }
        let wasHolding = reclaimHold.isHolding
        let events = reclaimHold.take(event, claims: claims, phoneGrid: phoneGrid, alternate: isAlternateScreen)
        if wasHolding != reclaimHold.isHolding {
            log.notice("surface \(self.surface, privacy: .public): \(wasHolding ? "reclaim hold ended" : unwanted ? "shown: holding a grid the phone did not ask for" : "hidden: holding the Mac's grid", privacy: .public)")
            if wasHolding {
                adoptedGridHeld = false
                reclaimDeadline?.cancel()
                reclaimDeadline = nil
            } else if unwanted, attached {
                claimAgain()
                armReclaimDeadline()
            }
        }
        deliver(events)
    }

    /// The screen's last drawing event was the reset before a replay (a new screen starts with none).
    private var screenAtReset = false

    /// Events for the screen, in order. A hold that ends starts its replay from a reset, and a
    /// `resized` replay brings its own: the screen gets one, so one replay reads as one rebuild.
    ///
    /// Not across a change of the Mac's rows or of its screen: the screen anchors its mirror at a
    /// reset for the rows the Mac has then (`TerminalRowShift`), so a replay at other rows needs
    /// its own reset (a tab attached ahead at the Mac's 30 rows, then the claim's 40: without a
    /// second reset the replay's cursor rows were counted from the first one's anchor).
    private func deliver(_ events: [TerminalSessionEvent]) {
        for event in events {
            switch event {
            case .output(let data):
                let reset = data == TerminalReclaimHold.reset
                if reset, screenAtReset { continue }
                screenAtReset = reset
                if reset { rowsAtReset = remoteRowsForScreen ?? reportedRows }
            case .hostGrid(_, let rows):
                remoteRowsForScreen = rows
                if rows != rowsAtReset { screenAtReset = false }
            case .alternateScreen:
                screenAtReset = false
            default:
                break
            }
            handler?(event)
        }
    }

    /// The Mac's rows as the screen last heard them (`hostGrid`), and the rows it anchored the last reset
    /// it got with: the rows it had heard, else the Mac's as reported. Nil while the Mac has reported
    /// none (a first attach's reset goes before its `vt-state`): the screen then anchors with the
    /// session's rows as they are when it feeds the reset, by then the Mac's own (a pane's, held back
    /// from a hidden page), so the first grid the screen hears ends the dedupe. Never the page's own
    /// claim in their place: a tab beside the one on screen was reset at the pane's rows, opened to
    /// the rows it claims, and with no second reset its shell's lines stayed where the pane's rows
    /// began, a screen above the cursor.
    private var remoteRowsForScreen: Int?
    private var rowsAtReset: Int?

    /// On screen with a grid the phone did not ask for: its size again, at
    /// once (not behind the outbox), unless a size is already on its way.
    /// The same size renews the lease and resizes nothing.
    private func claimAgain() {
        guard attached, replacing == nil, let client, let size = lastSize else { return }
        // A size already queued or on its way answers the same grid (an
        // attach's replay can land just after the attach queued its size).
        guard !(draining && drainingSize),
              !outbox.contains(where: { if case .size = $0 { true } else { false } }) else { return }
        // A claim sent moments ago is still being answered; the hold's deadline covers it.
        if let lastClaimAt, ContinuousClock.now - lastClaimAt < claimAnswerWindow { return }
        log.notice("surface \(self.surface, privacy: .public): the Mac sent a grid the phone did not ask for, claiming \(size.columns, privacy: .public)x\(size.rows, privacy: .public) again")
        sizeClaimed = true
        startLeaseRefresh()
        let surface = surface
        lastClaimAt = .now
        reclaimsSent += 1
        let generation = claimGeneration
        assert(!previewOnly, "a preview session never sends a size")
        sizesSent += 1
        Task { [weak self] in
            guard let reply = try? await client.request("resize-surface", params: ["surface": surface, "cols": size.columns, "rows": size.rows]) else { return }
            self?.claimAnswered(reply, generation: generation, client: client)
        }
    }

    /// A claim's answer. The Mac's sizing engine did not take the phone's size
    /// (`accepted: false`) and the size state names another device as the one
    /// that sets the grid: the grid the reclaim hold keeps is the one the Mac
    /// keeps, so it shows now, one round trip after the claim, not after
    /// ``reclaimWait``. A tap on a Workspaces row attaches ahead with no size;
    /// its page then claimed and waited the whole 1.5 s whenever the Mac's
    /// window set the grid (terminal-speed 2026-12-04).
    private func claimAnswered(_ reply: Data, generation: Int, client: DaemonClient) {
        guard self.client === client, attached, claimsSize, generation == claimGeneration, reclaimHold.isHolding,
              Self.sizeNotTaken(reply), let owner = hostGridOwnerName else { return }
        log.notice("surface \(self.surface, privacy: .public): the claim was not taken (\(owner, privacy: .public) sets the grid): the Mac's grid shows now")
        macKeepsGrid = true
        releaseReclaimHold()
    }

    /// A `resize-surface` answer that says the daemon's sizing did not take
    /// this view's size (`accepted: false`, `outcome: applied`).
    nonisolated static func sizeNotTaken(_ reply: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let data = object["data"] as? [String: Any] else { return false }
        return data["accepted"] as? Bool == false && data["outcome"] as? String == "applied"
    }

    /// The grid an attach that carried the phone's size was answered with, when
    /// the Mac keeps it: the attach's size state names another device as the one
    /// that sets the grid (the Mac's sizing policy kept its grid for this view),
    /// so no claim brings the phone's grid back and holding it for
    /// ``reclaimWait`` only leaves the page blank. Without that (no shared
    /// sizing, or this phone now sets the grid and the host's resize is late),
    /// the grid is held as before: the phone's may yet come, and the page never
    /// draws a grid twice.
    private func keepsAttachAnswer() -> Bool {
        guard attachAnswerPending, let lastClaimAt, ContinuousClock.now - lastClaimAt < claimAnswerWindow else { return false }
        return hostGridOwnerName != nil
    }

    /// Releases this view's size now, not behind the outbox: a request there
    /// waits for the answer to the one before it, which comes back behind
    /// the terminal's output, and the app may be suspended by then. The
    /// daemon runs one connection's requests in order, so the release still
    /// lands after any size sent before it. A link that fails under it
    /// leaves the size to the Mac's lease.
    private func releaseNow() {
        guard attached, replacing == nil, let client else {
            enqueue(.release)
            return
        }
        let surface = surface
        releasesInFlight += 1
        Task { [weak self] in
            defer { self?.releasesInFlight -= 1 }
            do {
                let reply = try await client.request("release-surface-size", params: ["surface": surface])
                if let error = Self.error(in: reply) {
                    log.error("release-surface-size failed: \(error, privacy: .public)")
                }
            } catch {
                log.notice("surface \(surface, privacy: .public): release-surface-size not answered (\(LinkController.reason(error), privacy: .public)); the Mac's lease ends the size")
            }
        }
    }

    /// Shows what the reclaim hold has, in order (`from`: the Mac's grid
    /// now, see `TerminalReclaimHold.release(from:)`).
    private func releaseReclaimHold(from grid: TerminalReclaimHold.Grid? = nil) {
        adoptedGridHeld = false
        reclaimDeadline?.cancel()
        reclaimDeadline = nil
        // The Mac's grid now, when the caller names none: a grid held before it was replaced by
        // its whole replay, and is never drawn (the Mac's own width for a frame, then the phone's).
        let events = reclaimHold.release(from: grid ?? reportedGrid)
        guard !events.isEmpty else { return }
        log.notice("surface \(self.surface, privacy: .public): reclaim hold released, \(events.count, privacy: .public) events shown")
        deliver(events)
    }

    /// Shown with the Mac's grid held. The Mac already at the phone's grid
    /// (no resize will answer the claim): what was held shows now.
    /// Otherwise, once attached, the claim has its deadline.
    private func settleReclaimHold() {
        guard claimsSize, reclaimHold.isHolding else { return }
        if let size = lastSize, reportedColumns == size.columns, reportedRows == size.rows {
            releaseReclaimHold(from: TerminalReclaimHold.Grid(columns: size.columns, rows: size.rows))
        } else if attached {
            armReclaimDeadline()
        }
    }

    /// The Mac's grid as last reported (`vt-state`, `resized`).
    private var reportedGrid: TerminalReclaimHold.Grid? {
        guard let columns = reportedColumns, let rows = reportedRows else { return nil }
        return TerminalReclaimHold.Grid(columns: columns, rows: rows)
    }

    /// Shown and attached with the Mac's grid held: the claim has
    /// `reclaimWait` to bring the phone's grid back (the Mac's policy may
    /// keep its own grid); then what was held shows.
    private func armReclaimDeadline() {
        reclaimDeadline?.cancel()
        let wait = reclaimWait
        reclaimDeadline = Task { [weak self] in
            // An intentional, bounded deadline (the claim's answer), not a
            // synchronization wait.
            do { try await Task.sleep(for: wait) } catch { return }
            guard let self, self.claimsSize, self.attached else { return }
            self.reclaimDeadline = nil
            // The Mac keeps its grid: later changes show as they come.
            self.macKeepsGrid = true
            self.releaseReclaimHold()
        }
    }

    private func setAlternate(_ on: Bool) {
        guard isAlternateScreen != on else { return }
        isAlternateScreen = on
        show(.alternateScreen(on))
    }

    /// The daemon detached this view (``DaemonTerminalDetach``). A terminal that lives on is
    /// attached again, by itself or by the person, with what was typed meanwhile kept for it;
    /// only the Mac's own answer (`resolve-terminal`: exited, gone) ends it.
    private func detached(reason: String?, by: String?) {
        guard handler != nil, !ended else { return }
        let canAskWhere = terminalID != nil || tabResourceID != nil
        let disposition = DaemonTerminalDetach.classify(reason: reason, by: by, canAskWhere: canAskWhere)
        log.notice("surface \(self.surface, privacy: .public): detached (reason \(reason ?? "-", privacy: .public)): \(String(describing: disposition), privacy: .public)")
        switch disposition {
        case .ended:
            endTerminal()
            return
        case .heldForPerson(let message):
            heldForPerson = message
        case .reattach:
            // A Mac that detaches each attach at once is bounded like any channel that drops
            // before it held (`quickDrops` in ``scheduleAutoReattach(_:)``): backoff, then Retry.
            break
        }
        // The channel is this view's no more: it ends as a dropped one does (typed keys wait for
        // the next attach), and its reader's own end later is a no-op.
        guard let client else {
            handler?(.connection(connectionState))
            return
        }
        channelEnded(client)
        Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "detached") }
    }

    /// The terminal ended with keys or a composer send still waiting for it: they never go, and
    /// the page hears so (``TerminalSessionEvent/inputNotSent(bytes:)``, a composer send's
    /// "not sent"), so the composer gets its text back instead of losing it.
    private func handBackQueuedInput() {
        guard input.contains(where: \.typed) else { input.removeAll(); return }
        dropDetachedInput(reason: "the terminal ended before they reached it")
    }

    /// The person takes back a view someone disconnected (Retry, a key): attach now.
    private func takeBackFromHold() {
        heldForPerson = nil
        attachRetries = 0
        gaveUp = false
        reconnect()
    }

    /// A `detached` with no id to ask the Mac about the terminal by: the end. The page's top toast
    /// says so (``TerminalSessionEvent/closedOnMac``); nothing is written into the terminal, which
    /// shows only what the Mac's terminal shows.
    private func endTerminal() {
        guard handler != nil, !ended else { return }
        ended = true
        attached = false
        if let client { self.client = nil; Task { await client.close() } }
        handBackQueuedInput()
        releaseReclaimHold()
        handler?(.closedOnMac)
    }

    // MARK: Outbox

    private func enqueue(_ item: Outgoing) {
        outbox.append(item)
        drain()
    }

    private func drain() {
        guard attached, replacing == nil, !draining, let client, !outbox.isEmpty else { return }
        draining = true
        let next = outbox.removeFirst()
        if case .size = next { drainingSize = true } else { drainingSize = false }
        let generation = claimGeneration
        let surface = surface
        Task { [weak self] in
            guard let self else { return }
            do {
                let cmd: String
                let reply: Data
                switch next {
                case .size(let columns, let rows):
                    // Hidden since it was queued (shown and hidden again in
                    // one turn): never sent, or it would claim a size no
                    // release follows. Hidden and shown again: the show
                    // queued the current size, so this one is stale (it
                    // would resize the Mac twice).
                    guard claimsSize, generation == claimGeneration else {
                        draining = false
                        drain()
                        return
                    }
                    assert(!previewOnly, "a preview session never sends a size")
                    sizesSent += 1
                    cmd = "resize-surface"
                    log.notice("surface \(surface, privacy: .public): resize-surface sent \(columns, privacy: .public)x\(rows, privacy: .public) cause=\(self.everAttached && self.attachRetries == 0 ? "requested" : "attach", privacy: .public)")
                    sizeClaimed = true
                    startLeaseRefresh()
                    lastClaimAt = .now
                    reply = try await client.request(cmd, params: ["surface": surface, "cols": columns, "rows": rows])
                    claimAnswered(reply, generation: generation, client: client)
                case .release:
                    cmd = "release-surface-size"
                    reply = try await client.request(cmd, params: ["surface": surface])
                }
                if let error = Self.error(in: reply) {
                    lastError = error
                    log.error("\(cmd, privacy: .public) failed: \(error, privacy: .public)")
                }
            } catch {
                // The channel failed under the request (a dead link): keep the
                // keystrokes for the reattach instead of dropping them.
                lastError = Self.diagnostic(error)
                if self.client === client {
                    self.client = nil
                    attached = false
                    stopLiveness()
                    handler?(.connection(connectionState))
                    scheduleAutoReattach("a size request failed on the attach channel")
                }
                outbox.insert(next, at: 0)
                draining = false
                return
            }
            draining = false
            drain()
        }
    }

    // MARK: Input lane

    /// Opens the input-lane channel for the attach `main` (a no-op without
    /// `openInput`). It is dropped with the attach channel, unless that one was only behind
    /// the terminal's output (``keepsInputLane``).
    private func openInputLane(for main: DaemonClient) {
        // A lane kept through the reattach is still the lane.
        guard let openInput, inputClient == nil else { return }
        Task { [weak self] in
            guard let lane = try? await openInput() else { return }
            await lane.start()
            guard let self, self.client === main, self.attached, self.inputClient == nil else {
                await lane.close()
                return
            }
            self.inputClient = lane
            let events = lane.events
            Task { [weak self] in
                for await _ in events {}
                guard let self, self.inputClient === lane else { return }
                self.inputClient = nil
                self.inputLaneLost()
            }
        }
    }

    /// Closes the input-lane channel (the Mac drops its daemon connection).
    private func dropInputLane() {
        guard let lane = inputClient else { return }
        inputClient = nil
        inputLaneLost()
        Task { await lane.close() }
    }

    /// The lane kept through a reattach is gone before the attach finished: keys wait for the
    /// attach, as they do without a lane.
    private func inputLaneLost() {
        guard keepsInputLane else { return }
        keepsInputLane = false
        if !attached { markInputDetached() }
    }

    /// Sends queued keystrokes as one `send`, on the input lane when open,
    /// else on the attach channel. Keys that waited longer than
    /// `inputHoldLimit` are dropped first.
    ///
    /// Reply age does not stop the pipeline: a high-latency link or one lost
    /// reply must not turn typing into stop-and-wait. The bounded in-flight
    /// window and each request's deadline bound a channel that truly stalls.
    /// The next batch goes out once this one is written, not when its reply
    /// comes (TUI fast scroll), up to `maxInputInFlight` unanswered. One
    /// small request at a time stalled a flick for the link's whole
    /// retransmission timeout (1 s, then 2 s) whenever a segment was lost on
    /// a relayed path; with later segments behind it, the duplicate ACKs
    /// repair the loss within a few segments. Writes stay in order (each
    /// waits for the last), and several are unanswered on one channel only:
    /// requests on two channels could reach the terminal out of order.
    ///
    /// When a channel fails, its other requests settle before anything new
    /// goes out (``inputSettled()``). A batch that was written may already
    /// have been typed on the Mac, and a doubled Return runs a command
    /// twice: it is never sent again, and neither is anything after it.
    private func drainInput() {
        guard takesKeys, replacing == nil, !inputWriting else { return }
        expireInput()
        // While the terminal attaches again only the kept lane takes keys: `client` is then the
        // new attach, not attached yet.
        guard !input.isEmpty, let target = attached ? inputClient ?? client : inputClient else { return }
        if input[0].key != nil, !sendKeys {
            // A batch that may have arrived, held for a resend, and the Mac no
            // longer takes keys (its app rolled back): sent again it could
            // run twice. Dropped with the keys after it, the screen told.
            let bytes = input.reduce(0) { $0 + ($1.typed ? $1.bytes.count : 0) }
            let pastes = input.compactMap(\.paste)
            input.removeAll()
            log.notice("surface \(self.surface, privacy: .public): \(bytes, privacy: .public) typed bytes not sent again (the Mac no longer takes send keys)")
            handler?(.inputNotSent(bytes: bytes))
            pastes.forEach(pasteWasNotSent)
            return
        }
        if inputInFlight > 0, inputRecovering || inputTarget !== target || inputInFlight >= Self.maxInputInFlight { return }
        inputWriting = true
        inputInFlight += 1
        inputTarget = target
        let number = nextInputBatch
        nextInputBatch += 1
        // A resend goes alone under its first key (other bytes under that key
        // would be dropped with it), and a composer paste goes alone as its
        // own request; new keys go together, up to the next resend or paste,
        // in order on the same channel.
        let resendKey = input[0].key
        let paste = input[0].paste
        let count = resendKey != nil || paste != nil ? 1 : (input.firstIndex { $0.key != nil || $0.paste != nil } ?? input.count)
        let taken = input.prefix(count)
        input.removeFirst(count)
        let typedAt = taken[taken.startIndex].at
        let batch = taken.reduce(into: Data()) { $0.append($1.bytes) }
        // The person's own bytes in it: a failed batch of terminal replies
        // alone is no "keys not sent".
        let typedBytes = taken.reduce(0) { $0 + ($1.typed ? $1.bytes.count : 0) }
        let key = resendKey ?? (sendKeys ? UUID().uuidString : nil)
        let resent = resendKey != nil
        let surface = surface
        let onLane = target !== client
        let deadline = inputRequestDeadline
        #if DEBUG
        let traced = TerminalLatencyTrace.shared.isTraced(self)
        #endif
        Task { [weak self] in
            guard let self else { return }
            var written = false
            do {
                let submit: @Sendable () async throws -> String = {
                    #if DEBUG
                    if traced { TerminalLatencyTrace.hit(.drain, data: batch) }
                    #endif
                    var params: [String: Any] = paste != nil
                        ? ["surface": surface, "text": String(decoding: batch, as: UTF8.self), "paste": true, "submit": true]
                        : ["surface": surface, "bytes": batch.base64EncodedString()]
                    if let key { params["key"] = key }
                    return try await target.submit("send", params: params, deadline: deadline)
                }
                // A lane request gets written and answered within seconds or
                // the lane is given up.
                let id: String
                if onLane {
                    guard let submitted = try await Self.within(.seconds(10), submit) else {
                        abandonInputLane(target, number: number, batch: batch, typed: typedBytes, key: key, resent: resent, paste: paste, wasWriting: true)
                        return
                    }
                    id = submitted
                } else {
                    id = try await submit()
                }
                #if DEBUG
                if traced { TerminalLatencyTrace.hit(.written, data: batch) }
                #endif
                written = true
                inputWriting = false
                if inputUnansweredSince == nil { inputUnansweredSince = instants.now() }
                inputProgress += 1
                armTailProbe()
                drainInput()
                let reply: Data
                if onLane {
                    guard let answer = try await Self.within(.seconds(10), { try await target.reply(to: id) }) else {
                        abandonInputLane(target, number: number, batch: batch, typed: typedBytes, key: key, resent: resent, paste: paste, wasWriting: false)
                        return
                    }
                    reply = answer
                } else {
                    reply = try await target.reply(to: id)
                }
                if let error = Self.error(in: reply) {
                    lastError = error
                    log.error("send failed: \(error, privacy: .public)")
                    // A composer paste the daemon refused: the screen gets its text back.
                    pasteWasNotSent(paste)
                } else {
                    if let paste { pasteNotSent[paste] = nil }
                    // The Mac's terminal took keys the person typed: the screen
                    // takes its "keys were not sent" notice down.
                    if typedBytes > 0 { handler?(.inputSent(bytes: typedBytes)) }
                }
            } catch {
                if !written { inputWriting = false }
                lastError = Self.diagnostic(error)
                inputRecovering = true
                if written || target === abandonedInputLane || Self.inputDeliveryUncertain(error) {
                    inputFailed.append((number, batch, typedAt, written: true, typed: typedBytes, key: key, resent: resent, spent: false, paste: paste))
                } else {
                    // Never written: safe to send again (on the attach channel
                    // when the lane failed, or after the reattach).
                    inputFailed.append((number, batch, typedAt, written: false, typed: typedBytes, key: key, resent: resent, spent: false, paste: paste))
                }
                if inputClient === target {
                    dropInputLane()
                } else if self.client === target {
                    self.client = nil
                    inputClient = nil
                    attached = false
                    stopLiveness()
                    // Fails this channel's other unanswered sends, which
                    // otherwise wait on a channel nobody reads.
                    Task { await target.close(code: DaemonClient.reattachCloseCode, reason: "send failed") }
                    handler?(.connection(connectionState))
                    // The keys it held are never sent again (above); the
                    // terminal comes back by itself, not at the next link.
                    scheduleAutoReattach("a send failed on the attach channel")
                }
            }
            inputSettled()
        }
    }

    /// A write deadline/cancellation can race a partial or completed write.
    /// Treat it like a lost reply: the Mac may have applied the keystrokes.
    static func inputDeliveryUncertain(_ error: any Error) -> Bool {
        error is CancellationError || (error as? LinkError)?.code == "write_timeout"
    }

    /// The input lane gave no answer in time (`wasWriting`: the batch's
    /// write itself hung): given up, and the batch is not sent again (the
    /// Mac may already have typed it) unless it has a `send` key.
    private func abandonInputLane(_ lane: DaemonClient, number: Int, batch: Data, typed: Int, key: String?, resent: Bool, paste: Int?, wasWriting: Bool) {
        log.error("send on the input lane got no answer; using the attach channel")
        abandonedInputLane = lane
        inputRecovering = true
        inputFailed.append((number, batch, now(), written: true, typed: typed, key: key, resent: resent, spent: resent, paste: paste))
        if wasWriting { inputWriting = false }
        if inputClient === lane { dropInputLane() }
        inputSettled()
    }

    /// A `send` was answered, failed or given up: the next batch may go.
    /// Once a failed channel's sends have all settled, its failed batches go
    /// back before newer keys, in order, unless one of them may have been
    /// typed already: then all of them are dropped and the screen is told,
    /// or, when the Mac takes `send` keys, that one goes again under its key
    /// (the Mac types a key at most once, and remembers it far longer than
    /// the hold).
    ///
    /// A resend whose channel failed too goes again under the same key, for
    /// as long as the hold from when it was typed lasts (``expireInput()``):
    /// when the Mac's terminal daemon dies, the input lane fails first and
    /// the attach channel is still the dead daemon's, so the first resend
    /// is written into it and fails at once (pair run L2: 1 of 50 keys lost
    /// in 1 of 3 kills, with nothing on screen for long enough to read).
    /// Only a resend the input lane left unanswered for its ten seconds
    /// does not go again: its hold restarted there, and a second round
    /// could type a command long after it was typed.
    private func inputSettled() {
        inputInFlight -= 1
        inputProgress += 1
        inputUnansweredSince = inputInFlight == 0 ? nil : instants.now()
        guard inputInFlight == 0 else {
            armTailProbe()
            return drainInput()
        }
        tailProbe?.cancel()
        tailProbe = nil
        inputTarget = nil
        abandonedInputLane = nil
        if inputRecovering {
            inputRecovering = false
            let failed = inputFailed.sorted { $0.number < $1.number }
            inputFailed.removeAll()
            // A written batch of terminal replies alone is no part of a
            // command: losing it costs the keys typed after it nothing.
            let uncertain = failed.filter { $0.written && $0.typed > 0 }
            // Back in the queue, in order: a batch that may have arrived (or
            // was a resend) keeps its key and goes alone; one never written
            // goes with the keys after it under a new key.
            let back = failed.filter { $0.typed > 0 }.map {
                (bytes: $0.bytes, at: $0.at, detached: true, typed: true, key: $0.written || $0.resent ? $0.key : nil, paste: $0.paste)
            }
            if !uncertain.isEmpty, sendKeys, uncertain.allSatisfy({ $0.key != nil && !$0.spent }) {
                // Sent again, from when it was typed: the hold still drops
                // it if the terminal stays away (``expireInput()``).
                log.notice("surface \(self.surface, privacy: .public): \(uncertain.count, privacy: .public) batch(es) that may have arrived go again under their send keys")
                input.insert(contentsOf: back, at: 0)
                markInputDetached()
            } else if !uncertain.isEmpty {
                // The keys typed since go too: no part of a command may run
                // after an earlier part that may be lost.
                let bytes = failed.reduce(0) { $0 + $1.typed } + input.reduce(0) { $0 + ($1.typed ? $1.bytes.count : 0) }
                let pastes = failed.compactMap(\.paste) + input.compactMap(\.paste)
                input.removeAll()
                log.notice("surface \(self.surface, privacy: .public): \(bytes, privacy: .public) typed bytes not sent again (the Mac may have typed them before the channel failed)")
                handler?(.inputNotSent(bytes: bytes))
                pastes.forEach(pasteWasNotSent)
            } else if !failed.isEmpty {
                // A batch of replies alone is stale after the outage (and a
                // written one may have arrived): dropped.
                input.insert(contentsOf: back, at: 0)
                markInputDetached()
            }
        }
        drainInput()
    }

    /// TUI scroll tail: when a `send` stays unanswered for
    /// ``tailProbeDelay`` with no other progress, three `ping`s go behind it
    /// on the same channel (twice at most per stall). A segment lost at the
    /// end of a flick has nothing behind it to produce duplicate ACKs, so it
    /// waited out the 1 s retransmission timeout; the pings' segments (or
    /// their replies, for a lost reply) bring the three duplicate ACKs that
    /// retransmit it at once. Nothing typed is ever sent twice.
    private func armTailProbe() {
        tailProbe?.cancel()
        guard attached, inputInFlight > 0, !inputRecovering, let target = inputTarget else {
            tailProbe = nil
            return
        }
        let mark = inputProgress
        let delay = tailProbeDelay
        tailProbe = Task { [weak self] in
            for _ in 0..<2 {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, self?.tailProbeStillDue(mark: mark, target: target) == true else { return }
                var ids: [String] = []
                for _ in 0..<3 where !Task.isCancelled {
                    // Disarming a probe is ordinary progress, not a failed write:
                    // cancellation must not close a healthy channel while its ping
                    // write is still awaiting the link.
                    guard let id = try? await target.submit("ping", closeChannelOnCancel: false) else { break }
                    ids.append(id)
                }
                // Collect the replies so none is left waiting in the client
                // (they end with the channel if it never answers).
                let sent = ids
                Task { for id in sent { _ = try? await target.reply(to: id) } }
            }
        }
    }

    /// Nothing was written or answered since the probe was armed, and the
    /// stalled sends are still on `target`.
    private func tailProbeStillDue(mark: Int, target: DaemonClient) -> Bool {
        guard attached, inputProgress == mark, inputInFlight > 0, !inputRecovering, inputTarget === target else { return false }
        log.info("surface \(self.surface, privacy: .public): send unanswered for \(self.tailProbeDelay, privacy: .public); tail probe")
        return true
    }

    /// One main-queue turn's input goes out as one `send`: Ghostty writes a
    /// scroll frame's wheel reports one by one.
    private func scheduleInputDrain() {
        guard !inputDrainScheduled else { return }
        inputDrainScheduled = true
        Task { [weak self] in
            guard let self else { return }
            inputDrainScheduled = false
            drainInput()
        }
    }

    /// `operation`'s result, or nil when it takes longer than `limit`. Does
    /// not wait for `operation` to notice cancellation (a request on a dead
    /// channel never does).
    private static func within<T: Sendable>(_ limit: Duration, clock: any Clock<Duration> = ContinuousClock(),
                                            _ operation: @escaping @Sendable () async throws -> T) async throws -> T? {
        let once = RaceOnce()
        let result: Result<T?, any Error> = await withCheckedContinuation { continuation in
            let timer = TaskBox()
            let work = Task {
                let result: Result<T?, any Error>
                do { result = .success(try await operation()) } catch { result = .failure(error) }
                if once.claim() {
                    timer.cancel()
                    continuation.resume(returning: result)
                }
            }
            timer.set(Task {
                try? await clock.sleep(for: limit)
                if !Task.isCancelled, once.claim() {
                    work.cancel()
                    continuation.resume(returning: .success(nil))
                }
            })
        }
        return try result.get()
    }

    /// The Mac's columns (`vt-state`, `resized`).
    private var reportedColumns: Int?
    /// The phone's last size request the Mac answered with another size.
    private struct Overruled { var asked: (columns: Int, rows: Int); var mac: (columns: Int, rows: Int) }
    private var overruled: Overruled?

    /// Events that arrived before the Mac confirmed the attach (nil: none held).
    private var heldEvents: [DaemonTerminalInbound]?
    /// Failed reattach attempts since the last good attach.
    private var attachRetries = 0
    /// Its first output was offered to ``TabLaunchTrace`` (a new tab's launch step).
    private var tracedOutput = false
    /// The reattach retries ran out; the next keystroke tries again.
    private var gaveUp = false
    /// Delays before retrying a failed reattach (seconds); then the error shows.
    static let defaultReattachBackoff: [Double] = [0.25, 0.5, 1, 2, 4, 8]
    var reattachBackoff = DaemonTerminalSession.defaultReattachBackoff

    // MARK: Self-recovery

    /// Leo, 2026-11-21: "i noticed intermittent 30s lag/disconnects on ios app
    /// on terminal." A channel that ended (or went silent) while the link
    /// stayed up waited for the whole link to die (20-35 s) or for ever.
    /// Now the session attaches again by itself, through the reattach backoff.
    private var autoReattach: Task<Void, Never>?
    /// The running reattach was started by ``scheduleAutoReattach(_:)``: a
    /// failure because there is no link stops it quietly (the new link
    /// reattaches every session), never into "Can't reach this terminal".
    private var autoReattaching = false
    /// When the attached channel attached (on ``clock``; nil once its drop was read).
    private var attachedAt: ContinuousClock.Instant?
    /// Attached channels in a row that dropped before they held ``attachHeldAfter``. An attach
    /// only shows the Mac answered, not that the channel holds: a channel that attaches and
    /// drops again and again backs off through ``reattachBackoff`` and gives up at its end,
    /// instead of reattaching every 250 ms for ever. Cleared by a channel that held, and by a
    /// caller's ``reconnect()`` (a new link, a key after giving up, Retry).
    private var quickDrops = 0
    /// How long an attached channel holds before its drop reattaches at once again.
    static let attachHeldAfter: Duration = .seconds(5)
    /// Asks the link to prove itself now (its quick probe), so a link that
    /// really died is redialed at once instead of after its heartbeat.
    public var onLinkSuspect: (@MainActor () -> Void)?
    /// What the liveness check asks the link before it calls the attach channel stuck
    /// (``TerminalLinkCheck``). Nil: an unanswered ping alone decides.
    public var linkCheck: TerminalLinkCheck?

    /// The liveness check of the attach channel while it is on screen: a
    /// `send` unanswered for ``livenessSendWait`` or no frame at all for
    /// ``livenessQuietWait`` sends a `ping`; no frame within
    /// ``livenessPingTimeout`` after it closes the channel and reattaches.
    /// The link's heartbeat only proves the Mac-to-phone direction (any frame
    /// skips its probe), so a broken uplink under streaming output stalled
    /// keys for 10-35 s.
    private var liveness: Task<Void, Never>?
    var livenessSendWait: Duration = .seconds(2)
    var livenessQuietWait: Duration = .seconds(3)
    var livenessPingTimeout: Duration = .seconds(2)
    /// With a ``linkCheck``: how long the check waits for the link's pong or the channel's answer
    /// to a second ping before it leaves the silence to the link, and how long the channel's
    /// answer may trail the link's pong (the daemon's turn after the link's).
    var livenessLinkWait: Duration = .seconds(6)
    var livenessLinkGrace: Duration = .milliseconds(500)
    static let livenessTick: Duration = .milliseconds(250)
    /// The oldest `send` written and not answered since (the last answer
    /// moves it), nil with none in flight.
    private var inputUnansweredSince: ContinuousClock.Instant?
    /// The oldest lease renewal (`resize-surface`) sent and not answered, nil with none.
    private var leaseUnansweredSince: ContinuousClock.Instant?
    /// Lease renewals sent on this channel and not answered yet.
    private var leaseInFlight = 0
    /// The oldest key or lease renewal the Mac has not answered yet.
    private var unansweredSince: ContinuousClock.Instant? {
        [inputUnansweredSince, leaseUnansweredSince].compactMap { $0 }.min()
    }
    /// The liveness check is running (tests).
    var livenessArmed: Bool { liveness != nil }
    /// What the running liveness check waits for on ``clock``: its next look at the channel, or
    /// its ping's answer. Nil while it looks at the channel and while no check runs. A test that
    /// moves a test clock moves it again only once the check waits again.
    enum LivenessWait: Sendable { case tick, ping, link, grace }
    private(set) var livenessWait: LivenessWait?

    /// The channel died under an attached session (it ended, a write failed,
    /// or it went silent): attach again without waiting for a new link. At
    /// once the first time: a reattach on a live link attaches in 15 to 40 ms,
    /// and the backoff's first 250 ms was most of what it cost
    /// (terminal-speed 2026-12-04). A channel that dropped before it held
    /// ``attachHeldAfter`` counts (`quickDrops`): each one in a row waits the
    /// backoff's next delay, and past its end the session gives up (Retry, or a
    /// key, tries again). A reattach that fails backs off through
    /// `attachRetries`, so a dead link never spins. A no-op once stopped or
    /// ended, while attached or attaching, and while the Mac is offline (its
    /// link reattaches every session when it comes back).
    private func scheduleAutoReattach(_ why: String) {
        guard handler != nil, !ended, !attached, !attaching, autoReattach == nil,
              heldForPerson == nil else { return }
        // Read at the drop: a channel that held proved the link; one that dropped at once did not.
        if let up = attachedAt, instants.now() - up >= Self.attachHeldAfter { quickDrops = 0 }
        attachedAt = nil
        let delay: Double
        if quickDrops == 0 {
            delay = 0
        } else if quickDrops - 1 < reattachBackoff.count {
            delay = reattachBackoff[quickDrops - 1]
        } else {
            log.notice("surface \(self.surface, privacy: .public): \(why, privacy: .public); \(self.quickDrops, privacy: .public) attaches in a row dropped before they held: giving up")
            dropInputLane()
            gaveUp = true
            handler?(.connection(connectionState))
            return
        }
        quickDrops += 1
        log.notice("surface \(self.surface, privacy: .public): \(why, privacy: .public); reattaching in \(delay, privacy: .public) s")
        onLinkSuspect?()
        let clock = clock
        autoReattach = Task { [weak self] in
            if delay > 0 { try? await clock.sleep(for: .seconds(delay)) }
            guard let self, !Task.isCancelled else { return }
            self.autoReattach = nil
            guard !self.macOffline, !self.gaveUp else { return }
            self.autoReattaching = true
            self.attachAgain()
        }
    }

    /// Starts (or restarts, for a new channel) the liveness check: only
    /// attached and on screen (``setClaimsSize(_:)``); it stops by itself
    /// when the channel changes, is hidden or the session stops.
    private func armLiveness() {
        liveness?.cancel()
        liveness = nil
        guard attached, claimsSize, handler != nil, let client else { return }
        let tick = Self.livenessTick
        let clock = clock, instants = instants
        livenessWait = nil
        liveness = Task { [weak self] in
            var position: UInt64 = 0
            // The last proof the channel is alive: a frame from the Mac, or an answered ping.
            var provenAt = instants.now()
            while !Task.isCancelled {
                self?.livenessWait = .tick
                do { try await clock.sleep(for: tick) } catch { return }
                if !Task.isCancelled { self?.livenessWait = nil }
                let seen = await client.receivedPosition
                guard let self, !Task.isCancelled, self.attached, self.claimsSize, self.client === client else { return }
                let at = instants.now()
                // The screen is behind and holds the Mac back: silence is ours, not the link's.
                if self.outputPaused { provenAt = at; position = seen; continue }
                if seen != position {
                    position = seen
                    // Output proves the Mac-to-phone direction only: a key still
                    // unanswered keeps its own clock (a broken uplink under a
                    // streaming terminal).
                    if self.unansweredSince == nil { provenAt = at }
                }
                let stalled = self.unansweredSince.map { at - max($0, provenAt) >= self.livenessSendWait } ?? false
                let quiet = self.unansweredSince == nil && at - provenAt >= self.livenessQuietWait
                guard stalled || quiet else { continue }
                let timeout = self.livenessPingTimeout
                self.livenessWait = .ping
                let answered = (try? await Self.within(timeout, clock: clock) {
                    try await client.request("ping", deadline: timeout, clock: clock)
                }) != nil
                guard !Task.isCancelled, self.client === client else { return }
                self.livenessWait = nil
                if answered {
                    provenAt = instants.now()
                    position = await client.receivedPosition
                    continue
                }
                // The ping may have spanned a link outage, or waits behind an upload's bytes:
                // the link says which (``TerminalLinkCheck``).
                if let link = self.linkCheck {
                    switch await self.askLink(link, client: client) {
                    case nil: return
                    case .stuck: break
                    case .answered:
                        provenAt = instants.now()
                        position = await client.receivedPosition
                        continue
                    case .linkSilent:
                        log.notice("surface \(self.surface, privacy: .public): ping unanswered and a second channel's too; the link is checked, the channel stays")
                        self.onLinkSuspect?()
                        continue
                    }
                }
                log.error("surface \(self.surface, privacy: .public): attach channel silent (\(stalled ? "send unanswered" : "no frame", privacy: .public), ping unanswered for \(timeout, privacy: .public)); reattaching")
                self.liveness = nil
                // With a link check, "stuck" means a second channel just answered: the link
                // carries data, so the input lane (its own channel) is not given up with it.
                self.channelEnded(client, keepingInputLane: self.linkCheck != nil)
                Task { await client.close(code: DaemonClient.reattachCloseCode, reason: "liveness") }
                return
            }
        }
    }

    private enum LinkAnswer { case answered, stuck, linkSilent }

    /// After a ping the channel did not answer in time: pings the channel again, then the link
    /// itself (``TerminalLinkCheck``). The channel answering first: slow, not stuck. The link's
    /// pong first and no answer within ``livenessLinkGrace`` of it: stuck. Neither within
    /// ``livenessLinkWait``: the link is silent or full. Nil when the check ended meanwhile.
    private func askLink(_ link: TerminalLinkCheck, client: DaemonClient) async -> LinkAnswer? {
        enum Heard: Sendable { case channel, link, late }
        let clock = clock
        let wait = livenessLinkWait, grace = livenessLinkGrace
        let (heard, feed) = AsyncStream<Heard>.makeStream()
        livenessWait = .link
        // The channel's ping is written before the link's: the same stream carries them in order.
        let channelPing = Task {
            if (try? await client.request("ping", deadline: wait, clock: clock)) != nil { feed.yield(.channel) }
        }
        let linkPing = Task { if await link.pong() { feed.yield(.link) } }
        let timer = Task {
            try? await clock.sleep(for: wait)
            feed.yield(.late)
        }
        defer {
            timer.cancel()
            linkPing.cancel()
            _ = channelPing
            feed.finish()
        }
        var first: Heard = .late
        for await next in heard { first = next; break }
        guard !Task.isCancelled, self.client === client else { return nil }
        var answer: LinkAnswer
        switch first {
        case .channel: answer = .answered
        case .late: answer = .linkSilent
        case .link:
            livenessWait = .grace
            let graceTimer = Task {
                try? await clock.sleep(for: grace)
                feed.yield(.late)
            }
            answer = .stuck
            for await next in heard {
                if next == .channel { answer = .answered }
                if next != .link { break }
            }
            graceTimer.cancel()
            guard !Task.isCancelled, self.client === client else { return nil }
        }
        livenessWait = nil
        return answer
    }

    private func stopLiveness() {
        liveness?.cancel()
        liveness = nil
        livenessWait = nil
    }

    /// The size the attach already carried (no separate resize needed).
    private var attachedWithSize: (columns: Int, rows: Int)?

    /// The surfaces to attach again on a new link: every open session's,
    /// except one the Mac's tree no longer lists (its tab was closed). Before
    /// the tree is known, all of them.
    /// A session exists only for a tab the phone saw in the tree, so a
    /// surface the tree no longer lists is a closed tab, not a new one.
    nonisolated public static func surfacesToReattach(_ sessions: [Int], tree: Set<Int>?) -> [Int] {
        guard let tree else { return sessions }
        return sessions.filter(tree.contains)
    }

    /// Whether a session attaches again on a new link: its surface is still
    /// listed, or its terminal is (on another surface after the Mac's daemon
    /// restarted; the reattach finds it by id). Before the tree is known, yes.
    nonisolated public static func shouldReattach(surface: Int, terminalID: String?, tabResourceID: String? = nil, tree: DaemonTree?) -> Bool {
        guard let tree else { return true }
        if tree.surfaces.values.contains(surface) { return true }
        if let tabResourceID, tree.terminalTabs.values.contains(tabResourceID) { return true }
        guard let terminalID else { return false }
        return tree.terminals.values.contains { $0.resourceID == terminalID || $0.id == terminalID }
    }

    // MARK: Size lease

    /// Listed in `set-client-info` and by the daemon in `identify`.
    static let sizeLeaseCapability = "size-lease-v1"
    /// The 8 s lease, refreshed every 2 s: a phone that went away without a
    /// release gives the Mac its grid back within 8 s, not 45 s.
    static let shortSizeLeaseCapability = "size-lease-v2"
    /// Shared sizing: `size-state` on the attach stream, `note-size-activity`.
    static let sharedSizingCapability = "shared-sizing-v1"
    /// `host-grid-view-v1`: this phone renders a Mac grid larger than its
    /// own (pans, letterboxes), so the daemon need not cap the PTY at it.
    static let hostGridViewCapability = "host-grid-view-v1"
    /// `replay_history_rows` on `attach-surface`: the replay holds the screen
    /// and only that many history rows (latest screen first).
    static let replayHistoryRowsCapability = "attach-replay-history-rows-v1"
    /// `send` takes `key`: a repeat of an applied key writes nothing.
    static let sendKeyCapability = "send-key-v1"
    /// `send` takes `submit` (with `paste`): Return in the same request as the paste.
    static let pasteSubmitCapability = "send-expect-agent-v1"
    /// `attach-surface` takes `expected_generation` and `expected_terminal_id` and refuses a
    /// surface number that is from another run of the daemon or names another terminal.
    static let attachIdentityCapability = "attach-identity-v1"
    /// What the attach channel lists in `set-client-info`.
    static let clientCapabilities = [shortSizeLeaseCapability, sizeLeaseCapability, sharedSizingCapability, hostGridViewCapability]

    /// The Mac's daemon sends an agent CLI's terminal (Claude Code, Codex, opencode) as the
    /// cells that changed instead of its PTY bytes (`agent-cli-frame` events).
    nonisolated static let agentCLIHybridCapability = "agent-cli-hybrid-v1"
    /// The same frames packed (`agent-cli-lean`): a Mac that knows it sends those instead.
    nonisolated static let agentCLIHybridLeanCapability = "agent-cli-hybrid-v2"
    /// Settings → Transport → Agent CLI Screen Changes (off by default), the
    /// `CmuxMobilePreferences.Key.agentCLIHybrid` key; read at each attach.
    nonisolated static let agentCLIHybridDefaultsKey = "cmuxMobile.settings.agentCLIHybrid"

    nonisolated static func agentCLIHybridEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: agentCLIHybridDefaultsKey)
    }

    /// What `set-client-info` declares: the hybrid stream only with the setting on.
    static func capabilities(agentCLIHybrid: Bool) -> [String] {
        agentCLIHybrid ? clientCapabilities + [agentCLIHybridCapability, agentCLIHybridLeanCapability] : clientCapabilities
    }

    /// While the size is claimed and the daemon leases it: the same size
    /// again every `sizeLeaseRefresh` (a same-size `resize-surface` renews
    /// the lease and never resizes the terminal). One refresher at a time.
    private func startLeaseRefresh() {
        guard leased, claimsSize, leaseTask == nil else { return }
        let interval = shortLease ? shortLeaseRefresh : sizeLeaseRefresh
        let clock = clock
        // The lease's own cadence (an intentional bounded delay), not a sync wait.
        leaseTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await clock.sleep(for: interval)
                guard !Task.isCancelled, let self else { return }
                self.refreshLease()
            }
        }
    }

    private func stopLeaseRefresh() {
        leaseTask?.cancel()
        leaseTask = nil
        leaseInFlight = 0
        leaseUnansweredSince = nil
    }

    /// Sent at once, not behind the outbox: a request there waits for the
    /// answer to the one before it, and on a slow link that wait could
    /// outlast the 8 s lease while the phone is on screen. A size already
    /// queued renews it when it goes out.
    private func refreshLease() {
        guard attached, replacing == nil, claimsSize, sizeClaimed, let client, let size = lastSize else { return }
        guard !outbox.contains(where: { if case .size = $0 { true } else { false } }) else { return }
        let surface = surface
        // An unanswered renewal starts the liveness check's clock as an unanswered key does:
        // its answer rides behind this terminal's output, so a renewal still unanswered means
        // the screen is that far behind the Mac (or the uplink broke). The check then pings
        // and attaches again, which skips the stale backlog and keeps the claim (T12).
        leaseInFlight += 1
        if leaseUnansweredSince == nil { leaseUnansweredSince = instants.now() }
        Task { [weak self] in
            let reply = try? await client.request("resize-surface", params: ["surface": surface, "cols": size.columns, "rows": size.rows])
            if let self, self.client === client, self.leaseInFlight > 0 {
                // Answers come in order: the next one in flight is the oldest now.
                self.leaseInFlight -= 1
                self.leaseUnansweredSince = self.leaseInFlight == 0 ? nil : self.instants.now()
            }
            guard let reply, Self.claimSuperseded(reply), let self, self.client === client, self.attached, !self.resyncAfterClose else { return }
            // The daemon retired this attach (its stream fell behind) and no longer
            // renews the lease for it: attach again before the lease runs out.
            log.notice("surface \(surface, privacy: .public): lease refresh superseded: attaching again")
            self.resyncAfterClose = true
            await client.close(code: DaemonClient.reattachCloseCode, reason: "superseded")
        }
    }

    /// A `resize-surface` answer for an attach the daemon retired (`outcome: superseded`):
    /// it neither applied the size nor renewed its lease.
    nonisolated static func claimSuperseded(_ reply: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any],
              let data = object["data"] as? [String: Any] else { return false }
        return data["outcome"] as? String == "superseded"
    }

    nonisolated static func lists(_ capability: String, _ identify: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: identify) as? [String: Any],
              let data = object["data"] as? [String: Any],
              let capabilities = data["capabilities"] as? [String] else { return false }
        return capabilities.contains(capability)
    }

    /// Whether the daemon takes the viewer's size in `attach-surface`.
    nonisolated static func acceptsInitialSize(_ identify: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: identify) as? [String: Any],
              let data = object["data"] as? [String: Any],
              let capabilities = data["capabilities"] as? [String] else { return false }
        return capabilities.contains("attach-initial-size")
    }

    private static func error(in reply: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return "bad reply" }
        if object["ok"] as? Bool == false { return (object["error"] as? String) ?? "refused" }
        if let error = object["error"] as? String { return error }
        return nil
    }
}

/// A task another task may cancel once it is set (``DaemonTerminalSession/within``).
private final class TaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var cancelled = false

    func set(_ task: Task<Void, Never>) {
        let cancelNow = lock.withLock { () -> Bool in
            self.task = task
            return cancelled
        }
        if cancelNow { task.cancel() }
    }

    func cancel() {
        let task = lock.withLock { () -> Task<Void, Never>? in
            cancelled = true
            return self.task
        }
        task?.cancel()
    }
}
