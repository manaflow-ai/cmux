import CmuxEgress
import Foundation
import CmuxNextCompat
import CmuxNextWakeups
import CmuxPagePushBound

/// The URLSession WebSocket behind ``AgentPaneTransport``. Its callbacks run on its own serial
/// queue; the queues are guarded by one Mutex that is never held across IO.
nonisolated final class AcpmuxPaneSocket: NSObject, URLSessionWebSocketDelegate, Sendable {
    struct Batch {
        var frames: [String]
        var closed: AgentPaneTransportClose?
        var more: Bool
    }

    struct State {
        var session: URLSession?
        var task: URLSessionWebSocketTask?
        var opening: CheckedContinuation<Void, any Error>?
        var opened = false
        var inbox = AcpmuxPageInbox()
        var inboxBytes = 0
        /// Replies kept from the page while this Mac enrolls on a peer and answers again, by page
        /// id (``AcpmuxDecisionContexts/Answer/enrollThenRetry(peer:pageID:frame:)``).
        var held: [String: String] = [:]
        /// The inbox's first frames up to the last one the page waits on (``pageWaits``); 0 for none.
        var awaitedThrough = 0
        /// The inbox's first frames up to the last reply to the page's own request (``answersPage``); 0 for none.
        var answeredThrough = 0
        /// Daemon frames received and not checked yet, and whether a pass over them is running.
        var raw: [String] = []
        var rawBytes = 0
        var processing = false
        /// The frames the running pass took from `raw` and has not queued yet: still counted against
        /// the bounds, so frames that arrive during a pass cannot slip past them.
        var passFrames = 0
        var passBytes = 0
        /// Every frame held for the page: unchecked, in the running pass, and queued.
        var heldFrames: Int { raw.count + passFrames + inbox.count + episode.deferred.count }
        var heldBytes: Int { rawBytes + passBytes + inboxBytes + episode.deferredBytes }
        /// Stream notifications left out since the page fell a full queue behind or was held
        /// (``AcpmuxPaneShedding``), and whether the episode's end is queued.
        var episode = PageShedEpisode()
        /// Nobody can see the pane (``setHidden(_:)``): its chat's stream is left out until it shows.
        var hidden = false
        /// Stream records left out while the pane was hidden (``AcpmuxPaneShedding/sheddableWhileHidden(_:method:)``);
        /// nil while none is. `hiddenShedEnding`: its end is queued.
        var hiddenShed: Int?
        var hiddenShedEnding = false
        /// The page is frozen (``setAsleep(_:)``): list notices are left out, and counted here.
        var asleep = false
        var sparedAsleep = 0
        var questionNotificationQueued = false
        var signaled = false
        var outstanding = 0
        var closed: AgentPaneTransportClose?
        var closeDelivered = false
        /// Told the queue's length after each enqueue (tests wait on it instead of a clock).
        var onQueued: (@Sendable (Int) -> Void)?
        /// Peer trust selectors are unsafe until this connection advertises support.
        var peerTrustSupported = false
        /// The daemon's person challenge from the `initialize` reply (cx-fcaq): unread, read
        /// (nil when the reply had none), and who waits for it.
        var challengeRead = false
        var challenge: AcpmuxPersonChallenge?
        var challengeWaiters: [CheckedContinuation<AcpmuxPersonChallenge?, Never>] = []
        /// Who waits for the close (``untilClosed()``): a person proof acpmux holds until its key.
        var closeWaiters: [CheckedContinuation<Void, Never>] = []

        /// The page stopped draining (``AgentPaneTransport/pageStalled``): its stream waits within
        /// ``AgentPaneTransport/Limits/hiddenQueuedBytes`` and is shed past it, never pushed as a backlog.
        var pageHeld = false

        /// A full flush waits: it goes even to a pane nobody can see (``pageWaits``), unless the page
        /// is held, whose stream waits within its own bound and is shed past it (``full(_:adding:)``).
        func backlogged(_ limits: AgentPaneTransport.Limits) -> Bool {
            !pageHeld && (inbox.count >= limits.maximumFramesPerFlush || inboxBytes >= limits.maximumBytesPerFlush)
        }

        /// The page is a full queue behind with `bytes` more: stream notifications are shed. A held
        /// page's queue is smaller: what it misses it reads again once it acks (``AcpmuxPaneShedding``).
        func full(_ limits: AgentPaneTransport.Limits, adding bytes: Int) -> Bool {
            limits.queueBounds.full(frames: heldFrames, bytes: heldBytes, adding: bytes, held: pageHeld)
        }

        /// Past the ceiling with `bytes` more: even a reply no longer queues.
        func pastCeiling(_ limits: AgentPaneTransport.Limits, adding bytes: Int) -> Bool {
            limits.queueBounds.pastCeiling(frames: heldFrames, bytes: heldBytes, adding: bytes)
        }

        /// Caught up enough to end a shed episode: a quarter of the queue or less waits. A held
        /// page is never caught up: its episode ends once it drains again, so it reads what it missed once.
        func caughtUp(_ limits: AgentPaneTransport.Limits) -> Bool {
            // The kept records the episode holds for its marker are not a backlog: counted, a few of them
            // would keep the page from ever being caught up.
            limits.queueBounds.caughtUp(frames: heldFrames - episode.deferred.count,
                                        bytes: heldBytes - episode.deferredBytes, held: pageHeld)
        }
    }

    private let request: URLRequest
    /// The path for a chat on another machine (``AcpmuxPaneWire``); nil for the local WebSocket.
    private let wire: (any AcpmuxPaneWire)?
    private let limits: AgentPaneTransport.Limits
    private let options: AcpmuxPermissionOptions
    private let sessions: AcpmuxPaneSessions
    private let decisions: AcpmuxDecisionContexts
    private let replacements: AcpmuxPaneReplacements
    /// The transport's id for this socket's connection (``AcpmuxPaneReplacements``).
    let connection: Int

    /// A page frame with this decoded `method` is about to go out on this socket: false refuses it
    /// (a start or open while a Sandboxed send runs, ``AcpmuxPaneReplacements``).
    func sendingPageFrame(method: String?) -> Bool {
        replacements.sending(method: method, connection: connection)
    }

    /// A start or open refused now while a Sandboxed send runs (``AcpmuxPaneReplacements/refuses(method:)``).
    func refusesPageFrame(method: String?) -> Bool {
        replacements.refuses(method: method)
    }

    /// A page frame ``sendingPageFrame(method:)`` let through did not go out.
    func pageFrameNotSent(method: String?) {
        replacements.notSent(method: method, connection: connection)
    }
    private let ids: AcpmuxRequestIds
    /// Sends a reply in place on (``AgentPaneAgentReply``); nil refuses every one.
    private let agentReplies: AgentPaneAgentReply.Send?
    private let onQuestionStateChanged: (@MainActor () -> Void)?
    private let signal: @Sendable () -> Void
    private let state = Mutex(State())
    let statusRead = AcpmuxStatusReadSlot()
    /// Ends an open the daemon never accepts after the transport's connect timeout (``start(timeout:)``).
    private let openDeadline = DemandTimer(owner: "agent-pane-socket-open")
    /// Checks the daemon's frames in passes, in order, while the receive loop goes on.
    private let inbound = DispatchQueue(label: "com.cmuxterm.app.next.agent-pane.inbound", qos: .userInitiated)

    init(request: URLRequest, wire: (any AcpmuxPaneWire)? = nil, limits: AgentPaneTransport.Limits,
         options: AcpmuxPermissionOptions, sessions: AcpmuxPaneSessions, decisions: AcpmuxDecisionContexts = AcpmuxDecisionContexts(),
         replacements: AcpmuxPaneReplacements = AcpmuxPaneReplacements(), connection: Int = 0, ids: AcpmuxRequestIds, agentReplies: AgentPaneAgentReply.Send? = nil, onQuestionStateChanged: (@MainActor () -> Void)? = nil, signal: @escaping @Sendable () -> Void) {
        self.request = request
        self.wire = wire
        self.limits = limits
        self.options = options
        self.sessions = sessions
        self.decisions = decisions
        self.replacements = replacements
        self.connection = connection
        self.ids = ids
        self.agentReplies = agentReplies
        self.onQuestionStateChanged = onQuestionStateChanged
        self.signal = signal
        super.init()
    }

    func start(timeout: TimeInterval) async throws {
        if let wire { return try await start(wire) }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        let session = CmuxEgress.session(site: "CmuxNextAgentPane.AcpmuxPaneSocket", configuration: .ephemeral, delegate: self, delegateQueue: queue)
        defer { openDeadline.cancel() }
        var request = request
        // A URLSession task's timeout is also how long it waits between frames, open or not: the
        // connect timeout here (10 s) ended a quiet chat's socket after 10 s without a frame, the
        // page lost its connection and rebuilt the chat (Leo, 2026-11-12: "WHY IS IT STILL NOT FIXED
        // YET"). An open socket waits as long as the chat is quiet; the connect timeout bounds only
        // the open (``openDeadline``), and a daemon gone silent is the page's liveness check's call.
        request.timeoutInterval = Self.quietSocketLimit
        let task = CmuxEgress.websocket(session, with: request, site: "CmuxNextAgentPane.AcpmuxPaneSocket")
        task.maximumMessageSize = AcpmuxPaneMethods.maximumFrameBytes
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let cancelled = state.withLock { state -> Bool in
                guard state.closed == nil else { return true }
                state.session = session
                state.task = task
                state.opening = continuation
                return false
            }
            if cancelled {
                session.invalidateAndCancel()
                continuation.resume(throwing: AgentPaneTransportError.closed)
            } else {
                task.resume()
                openDeadline.schedule(after: .seconds(timeout)) { [weak self] in self?.openTimedOut() }
            }
        }
    }

    /// How long an open socket may go without a frame before URLSession ends it: a day, so a quiet
    /// chat keeps its connection.
    static let quietSocketLimit: TimeInterval = 24 * 60 * 60

    /// The open is still unanswered at its deadline: it fails as a refused connect does.
    private func openTimedOut() {
        let task = state.withLock { state -> URLSessionWebSocketTask? in
            state.opened || state.closed != nil ? nil : state.task
        }
        guard let task else { return }
        AgentPaneTransport.logger.error("agent pane transport open timed out connection=\(self.connection, privacy: .public)")
        task.cancel(with: .goingAway, reason: nil)
        daemonClosed(code: 1006, reason: "connect timed out")
    }

    /// Opens the wire; its frames take the same inbound path as the WebSocket's.
    private func start(_ wire: any AcpmuxPaneWire) async throws {
        guard state.withLock({ $0.closed == nil }) else { throw AgentPaneTransportError.closed }
        try await wire.open(onFrame: { [weak self] text in self?.arrived(text) },
                            onClose: { [weak self] code, reason in self?.daemonClosed(code: code, reason: reason) })
        let closed = state.withLock { state -> Bool in
            guard state.closed == nil else { return true }
            state.opened = true
            return false
        }
        if closed {
            wire.cancel(code: 1000, reason: "")
            throw AgentPaneTransportError.closed
        }
    }

    // MARK: Inbound

    private func receive(_ task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(.string(let text)): self.arrived(text)
            case .success(.data(let data)): self.arrived(String(decoding: data, as: UTF8.self))
            case .success: break
            case .failure(let error): return self.socketFailed(error)
            }
            self.receive(task)
        }
    }

    /// A daemon frame: it waits for the next pass (``process()``), which checks every waiting
    /// frame in one hop. The bound covers the frames waiting and the frames queued for the page.
    /// A host read uses the daemon reply path, including its bounds, ids and reply filtering.
    func receiveLocalReply(_ text: String) { arrived(text) }

    /// A daemon frame for the page. A page a full queue behind loses stream notifications until it
    /// caught up, then reads what it missed (``AcpmuxPaneShedding``); replies and requests still
    /// queue, and only past the ceiling does the connection close.
    private func arrived(_ frame: String) {
        let received = Self.nativeUTF8(frame)
        // A page nobody sees hears no other chat's row (``setAsleep(_:)``). The scans run only while
        // it sleeps; the count is taken under the lock that a wake reads it under.
        if wire == nil, state.withLock({ $0.asleep }), AcpmuxPaneShedding.sparedWhileAsleep(received),
           !sessions.named(in: received),
           state.withLock({ state -> Bool in
               guard state.closed == nil, state.asleep else { return false }
               state.sparedAsleep += 1
               return true
           }) {
            return
        }
        let bytes = received.utf8.count
        // The plain path: shown, nothing shed and room left, one lock and no scan.
        let decided = state.withLock { state -> Bool? in
            guard state.closed == nil else { return false }
            if state.episode.running || state.hidden || state.hiddenShed != nil || state.full(limits, adding: bytes) { return nil }
            return admit(received, bytes: bytes, into: &state)
        }
        if let start = decided {
            if start { inbound.async { [self] in process() } }
            return
        }
        let method = AcpmuxPaneShedding.notificationMethod(received)
        let sheddable = AcpmuxPaneShedding.sheddable(received, method: method)
        let hiddenSheddable = sheddable && AcpmuxPaneShedding.sheddableWhileHidden(received, method: method)
        enum Outcome { case queued(start: Bool), shed(first: Bool), hiddenShed(start: Bool), overflow, gone }
        let outcome = state.withLock { state -> Outcome in
            guard state.closed == nil else { return .gone }
            // A pane nobody sees: its chat's stream waits in the daemon, not here and not in the page. The first
            // record left out is replaced by the start marker, so the page knows where its chat stops being whole.
            if hiddenSheddable, state.hidden || state.hiddenShed != nil {
                let first = state.hiddenShed == nil
                state.hiddenShed = (state.hiddenShed ?? 0) + 1
                guard first else { return .hiddenShed(start: false) }
                let marker = AcpmuxPaneShedding.hiddenStartMarker
                return .hiddenShed(start: admit(marker, bytes: marker.utf8.count, into: &state))
            }
            switch state.episode.admit(sheddable: sheddable, full: state.full(limits, adding: bytes),
                                       pastCeiling: state.pastCeiling(limits, adding: bytes)) {
            case .shed(let first): return .shed(first: first)
            case .overflow: return .overflow
            case .queue: return .queued(start: admit(received, bytes: bytes, into: &state))
            }
        }
        switch outcome {
        case .queued(let start), .hiddenShed(let start): if start { inbound.async { [self] in process() } }
        case .shed(let first):
            if first {
                AgentPaneTransport.logger.notice("agent pane transport shedding stream notifications: the page is a full queue behind connection=\(self.connection, privacy: .public)")
            }
            // Ends once the page caught up (``take(maximumFrames:maximumBytes:)``); a page that
            // drained while this frame was scanned is caught up already.
            endSheddingIfCaughtUp()
        case .overflow: close(code: 1008, reason: "inbound overflow", error: .inboundOverflow)
        case .gone: break
        }
    }

    /// Appends a frame for the next pass; true when a pass must start.
    private func admit(_ text: String, bytes: Int, into state: inout State) -> Bool {
        state.raw.append(text)
        state.rawBytes += bytes
        guard !state.processing else { return false }
        state.processing = true
        return true
    }

    /// Queues the end of a shed episode once the page caught up: on the inbound queue, after the
    /// pass over frames that came before it, so the page reads what it missed from where they end.
    private func endSheddingIfCaughtUp() {
        let queue = state.withLock { state -> Bool in
            guard state.closed == nil else { return false }
            return state.episode.beginEnding(caughtUp: state.caughtUp(limits))
        }
        if queue { inbound.async { [self] in endShedding() } }
    }

    private func endShedding() {
        let ending = state.withLock { state -> PageShedEpisode.Ending? in
            let ending = state.episode.end()
            return state.closed == nil ? ending : nil
        }
        guard let ending else { return }
        AgentPaneTransport.logger.notice("agent pane transport shed stream notifications dropped=\(ending.dropped, privacy: .public) connection=\(self.connection, privacy: .public); the page reads them again")
        // Awaited: a hidden page gets it too, so its chat is whole when it is shown. The prompts
        // and permission records kept in the episode go right after it (``PageShedEpisode/deferred``).
        enqueue([AcpmuxPaneShedding.lagMarker(dropped: ending.dropped)] + ending.deferred, awaited: 1)
    }

    /// One pass after another over the waiting daemon frames, in order: the duplicate check, the
    /// observer parse when needed, and the page enqueue. Opaque notifications stay as their
    /// original text, avoiding a parse and re-encode on the hot streaming path.
    private func process() {
        var batch = takeRaw()
        while !batch.isEmpty {
            var page: [String] = []
            var awaited = 0
            var answers = 0
            var questionsChanged = false
            for text in batch {
                switch ids.toPage(text) {
                case .drop:
                    continue
                case .close:
                    enqueue(page, awaited: awaited, answers: answers, endsPass: true)
                    state.withLock { $0.processing = false }
                    return close(code: 1008, reason: "duplicate key", error: .duplicateKey)
                case .page(let fresh, let object, let method):
                    if let object {
                        if method == AcpmuxPaneMethods.initialize { readChallenge(object) }
                        // The observers read the same parse the page gets.
                        options.observe(object, replyTo: method)
                        sessions.observe(object)
                        sessions.observeFolder(object, replyTo: method)
                        if wire != nil { sessions.observeTabSession(object, replyTo: method) }
                        // Any pending change, a tool permission's too: the other-install line reads them all.
                        let questionVersion = decisions.pendingQuestionVersion()
                        let pendingVersion = decisions.pendingVersion()
                        let held = decisions.observe(object, replyTo: method)
                        questionsChanged = questionsChanged || decisions.pendingQuestionVersion() != questionVersion
                            || decisions.pendingVersion() != pendingVersion
                        // A peer's refusal of the person's signed answer for want of enrollment:
                        // the page keeps waiting on its answer while the transport enrolls this
                        // Mac there and sends it again (``releaseHeld(_:)``, ``dropHeld(_:)``).
                        if let held {
                            state.withLock { $0.held[held] = fresh }
                            signal()
                            continue
                        }
                        replacements.observe(object, replyTo: method, connection: connection)
                        if Self.pageWaits(on: object) { awaited += 1 }
                        if Self.answersPage(object) { answers += 1 }
                    } else if Self.pageWaits(on: fresh, method: method) {
                        // Opaque notifications still wake a hidden page for the small set of
                        // delivery-boundary events; their raw text is enough to identify them.
                        awaited += 1
                    }
                    page.append(fresh)
                case .reply(let fresh, _):
                    // A reply no observer reads (a history page with no permission record): the
                    // page asked for it and waits on it (``pageWaits(on:)``, ``answersPage(_:)``).
                    awaited += 1
                    answers += 1
                    page.append(fresh)
                case .complete(let object, let pageID, let subject):
                    switch AgentPaneAgentReply.step(object, pageID: pageID, subject: subject, sessions: sessions,
                                                    canSend: agentReplies != nil) {
                    case .answer(let frame): if let frame { page.append(frame) }
                    case .send(let reply): sendReply(reply, pageID: pageID)
                    }
                }
            }
            enqueue(page, awaited: awaited, answers: answers, endsPass: true)
            if questionsChanged { notifyQuestionsChanged() }
            batch = takeRaw()
        }
    }

    private func notifyQuestionsChanged() {
        let queue = state.withLock { state in
            guard !state.questionNotificationQueued else { return false }
            state.questionNotificationQueued = true
            return true
        }
        guard queue else { return }
        // task-owner: one coalesced native projection update, only after question state changes.
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.state.withLock { $0.questionNotificationQueued = false }
            self.onQuestionStateChanged?()
        }
    }

    /// Sends a reply in place on as its chat; the page gets the answer once the daemon took it or
    /// refused it, after the frames already queued.
    private func sendReply(_ reply: AgentPaneAgentReply, pageID: String) {
        guard let agentReplies else { return }
        // task-owner: one reply's send; its answer joins the page queue, which a closed socket drops
        Task { [weak self] in
            let answer = await AgentPaneAgentReply.sent(reply, pageID: pageID, send: agentReplies)
            if let answer { self?.inject(answer) }
        }
    }

    /// Whether this connection advertised peer trust routing in its initialize reply.
    var supportsPeerTrust: Bool { state.withLock { $0.peerTrustSupported } }

    /// The `initialize` reply's `_meta.acpmux.personChallenge`, for the host's proof.
    private func readChallenge(_ object: [String: Any]) {
        let acpmux = ((object["result"] as? [String: Any])?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
        let extensions = acpmux?["extensions"] as? [String] ?? []
        state.withLock { $0.peerTrustSupported = extensions.contains("acp.trust.peer-v1") }
        let challenge = (((object["result"] as? [String: Any])?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any])?["personChallenge"]
            .flatMap { $0 as? [String: Any] }
            .flatMap { c -> AcpmuxPersonChallenge? in
                guard let nonce = c["nonce"] as? String, let connection = c["connection"] as? String else { return nil }
                return AcpmuxPersonChallenge(nonce: nonce, connection: connection, reprove: c["reprove"] as? Bool ?? false)
            }
        resolveChallenge(challenge)
    }

    private func resolveChallenge(_ challenge: AcpmuxPersonChallenge?) {
        let waiters = state.withLock { state -> [CheckedContinuation<AcpmuxPersonChallenge?, Never>] in
            guard !state.challengeRead else { return [] }
            state.challengeRead = true
            state.challenge = challenge
            defer { state.challengeWaiters = [] }
            return state.challengeWaiters
        }
        for waiter in waiters { waiter.resume(returning: challenge) }
    }

    /// The person challenge of this connection, once the `initialize` reply arrived; nil when it
    /// had none or the socket closed first. Only the local WebSocket has one (not a remote wire).
    /// Returns once this connection closed (at once when it already has): the end of a person
    /// proof acpmux holds until its key lands (`hub/person.rs` `proves_when_keyed`).
    func untilClosed() async {
        await withCheckedContinuation { waiter in
            let closed = state.withLock { state -> Bool in
                if state.closed != nil { return true }
                state.closeWaiters.append(waiter)
                return false
            }
            if closed { waiter.resume() }
        }
    }

    func personChallenge() async -> AcpmuxPersonChallenge? {
        guard wire == nil else { return nil }
        return await withCheckedContinuation { waiter in
            let now = state.withLock { state -> (Bool, AcpmuxPersonChallenge?) in
                if state.challengeRead || state.closed != nil { return (true, state.challenge) }
                state.challengeWaiters.append(waiter)
                return (false, nil)
            }
            if now.0 { waiter.resume(returning: now.1) }
        }
    }

    /// The waiting daemon frames; an empty take ends the pass (under the same lock as `arrived`).
    private func takeRaw() -> [String] {
        state.withLock { state in
            let batch = state.raw
            state.passFrames = batch.count
            state.passBytes = state.rawBytes
            state.raw = []
            state.rawBytes = 0
            if batch.isEmpty { state.processing = false }
            return batch
        }
    }

    /// The page stopped draining, or drains again (``AgentPaneTransport/pageStalled``). Released, a
    /// shed episode ends after the held frames, so the page reads what it missed in one read.
    func setHeld(_ held: Bool) {
        let released = state.withLock { state -> Bool in
            guard state.pageHeld != held else { return false }
            state.pageHeld = held
            return !held
        }
        if released { endSheddingIfCaughtUp() }
    }

    var isHeld: Bool { state.withLock { $0.pageHeld } }

    /// Whether a pane nobody can see gets the waiting frames now (``pageWaits(on:)``).
    var pageWaits: Bool { state.withLock { $0.awaitedThrough > 0 || $0.closed != nil || $0.backlogged(limits) } }

    /// Whether the waiting frames answer a request the page sent (``answersPage(_:)``): a pane nobody
    /// can see gets them without its hidden interval (``AgentPaneFramePacer``).
    var answersWaiting: Bool { state.withLock { $0.answeredThrough > 0 } }

    /// Frames for the page, in order, with one wake for the pacer; `awaited` of them the page waits
    /// on, `answers` of those replies to its own requests.
    /// `endsPass`: these are what the running pass kept of its batch; under the same lock its count
    /// leaves the bounds as the frames enter the inbox.
    private func enqueue(_ frames: [String], awaited: Int = 0, answers: Int = 0, endsPass: Bool = false) {
        guard !frames.isEmpty else {
            if endsPass { state.withLock { $0.passFrames = 0; $0.passBytes = 0 } }
            return
        }
        // A pass's transcript records kept in a shed episode wait for its marker (``PageShedEpisode/deferred``).
        // Passes and the episode's end run on the inbound queue, so it cannot end before this lock.
        // Only a record the episode keeps waits (a prompt, a permission ask): one it would shed that was
        // checked after the episode began came in before it, so its seq is below the hole and it goes now.
        // Held back, every such record counted against ``State/caughtUp(_:)`` and the episode never ended.
        let records: [Int: Int] = endsPass && state.withLock({ $0.episode.running })
            ? Dictionary(uniqueKeysWithValues: frames.indices.filter { AcpmuxPaneShedding.transcriptRecord(frames[$0]) && !AcpmuxPaneShedding.sheddable(frames[$0]) }
                .map { ($0, frames[$0].utf8.count) })
            : [:]
        let bytes = frames.reduce(0) { $0 + $1.utf8.count }
        let (wake, queued, onQueued) = state.withLock { state -> (Bool, Int, (@Sendable (Int) -> Void)?) in
            if endsPass {
                state.passFrames = 0
                state.passBytes = 0
            }
            guard state.closed == nil else { return (false, 0, nil) }
            if records.isEmpty || !state.episode.running {
                state.inbox.append(contentsOf: frames)
                state.inboxBytes += bytes
            } else {
                for (index, frame) in frames.enumerated() {
                    if let size = records[index], state.episode.deferRecord(frame, bytes: size) { continue }
                    state.inbox.append(frame)
                    state.inboxBytes += frame.utf8.count
                }
            }
            if awaited > 0 { state.awaitedThrough = state.inbox.count }
            if answers > 0 { state.answeredThrough = state.inbox.count }
            // A pacer holding a hidden pane's frames is woken again for frames its page waits on.
            let wake = !state.signaled || awaited > 0 || state.backlogged(limits)
            state.signaled = true
            return (wake, state.inbox.count, state.onQueued)
        }
        if wake { signal() }
        onQueued?(queued)
    }

    var isClosed: Bool { state.withLock { $0.closed != nil } }

    /// The socket's state under its lock, for its extensions in other files (``setHidden(_:)``).
    func withState<T>(_ body: (inout State) -> T) -> T { state.withLock { body(&$0) } }

    /// Runs `work` on the inbound queue, after the passes queued before it.
    func onInbound(_ work: @escaping @Sendable () -> Void) { inbound.async(execute: work) }

    /// ``enqueue(_:awaited:answers:)`` for the socket's extensions in other files.
    func enqueueForPage(_ frames: [String], awaited: Int) { enqueue(frames, awaited: awaited) }

    /// Tests: returns once every inbound pass queued so far ran (frames checked and queued for the
    /// page, a shed episode's end). Off the main thread only.
    func waitForInboundPasses() { inbound.blockingSync {} }

    var queuedFrames: Int { state.withLock { $0.inbox.count } }
    /// Bytes of every frame held for the page: unchecked, in the running pass, and queued.
    var heldBytes: Int { state.withLock { $0.heldBytes } }

    /// Queues a frame the host made (a refusal) as if the daemon had sent it.
    /// The relay's own answer to a refused request, straight to the page queue. It can reach the page
    /// before earlier daemon frames that still wait in `raw` for the inbound pass.
    func inject(_ text: String) { enqueue([text], awaited: 1, answers: 1) }

    /// The page gets the reply kept for page id `pageID` after all (the enroll failed, or its
    /// answer could not go again): false when none is kept.
    @discardableResult
    func releaseHeld(_ pageID: String) -> Bool {
        guard let text = state.withLock({ $0.held.removeValue(forKey: pageID) }) else { return false }
        inject(text)
        return true
    }

    /// The reply kept for page id `pageID` is moot: its answer went again, and the page gets
    /// that one's reply instead.
    func dropHeld(_ pageID: String) {
        _ = state.withLock { $0.held.removeValue(forKey: pageID) }
    }

    /// Up to `maximumFrames` frames and `maximumBytes` bytes (at least one frame), and the close
    /// once every frame before it was taken. Dropped queues on an overflow close are not kept.
    func take(maximumFrames: Int, maximumBytes: Int) -> Batch {
        let batch = state.withLock { state -> Batch in
            var count = 0
            var bytes = 0
            while count < min(maximumFrames, state.inbox.count) {
                let size = state.inbox[count].utf8.count
                if count > 0, bytes + size > maximumBytes { break }
                bytes += size
                count += 1
            }
            let frames = state.inbox.removeFirst(count)
            state.awaitedThrough = max(0, state.awaitedThrough - count)
            state.answeredThrough = max(0, state.answeredThrough - count)
            state.inboxBytes -= bytes
            var closed: AgentPaneTransportClose?
            if state.inbox.isEmpty, let close = state.closed, !state.closeDelivered {
                state.closeDelivered = true
                closed = close
            }
            let more = !state.inbox.isEmpty
            if !more { state.signaled = false }
            return Batch(frames: frames, closed: closed, more: more)
        }
        if batch.closed == nil { endSheddingIfCaughtUp() }
        return batch
    }

    // MARK: Outbound

    /// Nil when the frame was handed to the socket.
    func send(_ text: String) -> AgentPaneTransportError? {
        if let wire { return send(text, on: wire) }
        let outcome = state.withLock { state -> Result<URLSessionWebSocketTask, AgentPaneTransportError> in
            guard state.closed == nil, let task = state.task, state.opened else { return .failure(.closed) }
            guard state.outstanding < limits.maximumOutstandingSends else { return .failure(.outboundOverflow) }
            state.outstanding += 1
            return .success(task)
        }
        switch outcome {
        case .failure(let error): return error
        case .success(let task):
            task.send(.string(text)) { [weak self] error in
                guard let self else { return }
                self.state.withLock { $0.outstanding -= 1 }
                if error != nil { self.daemonClosed(code: 1006, reason: "") }
            }
            return nil
        }
    }

    /// Tests: fills the outbound bound, so the next send is refused with
    /// ``AgentPaneTransportError/outboundOverflow`` whatever sends are still in flight.
    func fillOutboundForTests() {
        state.withLock { $0.outstanding += limits.maximumOutstandingSends }
    }

    /// The wire's send, under the same outstanding bounds as the WebSocket's.
    private func send(_ text: String, on wire: any AcpmuxPaneWire) -> AgentPaneTransportError? {
        let refusal = state.withLock { state -> AgentPaneTransportError? in
            guard state.closed == nil, state.opened else { return .closed }
            guard state.outstanding < limits.maximumOutstandingSends else { return .outboundOverflow }
            state.outstanding += 1
            return nil
        }
        if let refusal { return refusal }
        wire.send(text) { [weak self] sent in
            guard let self else { return }
            self.state.withLock { $0.outstanding -= 1 }
            if !sent { self.daemonClosed(code: 1006, reason: "") }
        }
        return nil
    }

    // MARK: Close

    /// Closes the socket (the host's decision): queued inbound frames are dropped on an error.
    func close(code: Int, reason: String, error: AgentPaneTransportError?) {
        let (task, session, wake, first) = state.withLock { state -> (URLSessionWebSocketTask?, URLSession?, Bool, Bool) in
            guard state.closed == nil else { return (nil, nil, false, false) }
            state.closed = AgentPaneTransportClose(code: code, reason: reason, error: error)
            if error != nil {
                state.inbox.removeAll()
                state.awaitedThrough = 0
                state.answeredThrough = 0
                state.inboxBytes = 0
            }
            // Always woken: the close goes even to a hidden pane (``pageWaits``).
            state.signaled = true
            return (state.task, state.session, true, true)
        }
        task?.cancel(with: URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure, reason: Data(reason.utf8))
        session?.finishTasksAndInvalidate()
        if first, let wire { wire.cancel(code: code, reason: reason) }
        resolveChallenge(nil)
        // No frame is taken in once closed: after the pass already queued, this connection's starts can't be answered.
        if first { inbound.async { [self] in replacements.ended(connection: connection) } }
        if wake { signal() }
    }

    /// The socket ended on its own (the daemon closed it, or IO failed). The close goes through the
    /// inbound queue, after every frame that arrived before it, so the page gets the daemon's last
    /// frames first. (A host close with an error, ``close(code:reason:error:)``, still drops them.)
    private func daemonClosed(code: Int, reason: String) {
        inbound.async { [self] in finish(code: code, reason: reason, error: nil) }
    }

    private func finish(code: Int, reason: String, error: AgentPaneTransportError?) {
        let (opening, session, wake, closeWaiters) = state.withLock { state -> (CheckedContinuation<Void, any Error>?, URLSession?, Bool, [CheckedContinuation<Void, Never>]) in
            let opening = state.opening
            state.opening = nil
            let closeWaiters = state.closeWaiters
            state.closeWaiters = []
            guard state.closed == nil else { return (opening, nil, false, closeWaiters) }
            state.closed = AgentPaneTransportClose(code: code, reason: reason, error: error)
            state.signaled = true
            return (opening, state.session, true, closeWaiters)
        }
        opening?.resume(throwing: AgentPaneTransportError.connectFailed)
        // On the inbound queue, after every frame that came before the close was read: a start this
        // connection never answered no longer holds the tab (``AcpmuxPaneReplacements/ended(connection:)``).
        replacements.ended(connection: connection)
        for waiter in closeWaiters { waiter.resume() }
        session?.finishTasksAndInvalidate()
        resolveChallenge(nil)
        if wake { signal() }
    }

    // MARK: URLSessionWebSocketDelegate

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol subprotocol: String?) {
        let opening = state.withLock { state -> CheckedContinuation<Void, any Error>? in
            state.opened = true
            let opening = state.opening
            state.opening = nil
            return opening
        }
        receive(webSocketTask)
        opening?.resume()
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask,
                    didCloseWith closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        daemonClosed(code: closeCode.rawValue, reason: reason.map { String(decoding: $0, as: UTF8.self) } ?? "")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        guard let error else { return daemonClosed(code: 1006, reason: "") }
        socketFailed(error)
    }

    /// The socket's IO failed: the page hears why in the close's reason (the page counts its lost
    /// connections by it), and the log keeps it, where before every failure was a bare 1006.
    private func socketFailed(_ error: any Error) {
        let failure = error as NSError
        let reason = "\(failure.domain) \(failure.code)"
        AgentPaneTransport.logger.notice("agent pane transport socket failed connection=\(self.connection, privacy: .public) error=\(reason, privacy: .public)")
        daemonClosed(code: 1006, reason: reason)
    }
}
