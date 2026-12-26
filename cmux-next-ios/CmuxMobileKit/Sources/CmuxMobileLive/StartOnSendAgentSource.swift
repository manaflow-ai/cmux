import CmuxMobileAgentChat
import CmuxMobileArtifacts
import CmuxMobileModel
import Foundation
import OSLog

private let startLog = Logger(subsystem: "dev.cmux.mobile", category: "agent-start")

/// An agent tab with no acpmux session yet (a new tab on the Mac or this phone that no one
/// sent a message in): the phone's first message starts the chat itself, as the Mac's first
/// send does, with nothing done on the Mac.
///
/// - The message shows in the transcript at once, as the person's, with "Starting <agent>…"
///   in place of "Working"; the composer never waits. More messages queue behind it, in order.
/// - The Mac's daemon starts the chat in the tab's folder and agent and binds it to the tab
///   (``Hooks/start``, `agent-session-start`). The queued messages then go to that session
///   under their own prompt ids (acpmux runs an id once), and the coordinator rebuilds the
///   chat on the session's source once the Mac's tree lists the binding.
/// - The home folder itself asks the Mac's own "Start in your home folder?" in the chat (the
///   permission bar); Use Home Folder starts again with it confirmed.
/// - A folder no agent was trusted in yet: the Mac's "Trust this folder?" in the chat; a folder
///   the person marked Don't Trust: the Mac's receipt ("You marked <folder> Don't Trust") with
///   Trust Folder and Not Now, as the Mac's pane keeps it open with Trust Folder.
/// - The Mac offline: the messages wait ("Waiting for <Mac>…") and go once it is back. A start
///   that fails, Don't Start, Stop, or a Mac too old to start it: every waiting message comes
///   back to the composer with the chat's one-line why. None is ever dropped.
/// - Nothing shows before the first message: no notice that the agent hasn't started (I51).
/// - The composer's picker shows before the first message, with the Mac's own choices for the
///   tab's harness (``Hooks/choices``: its models, each one's effort levels, its modes, as the
///   Mac's `_acpmux/harnesses` and `_acpmux/models` report them; the last ones kept show at once
///   and the Mac's answer replaces them). It says it loads until the Mac answered. A pick made
///   now is what the first message starts the chat with (``Hooks/startWith``).
@MainActor
public final class StartOnSendAgentSource: AgentSessionSource {
    /// What the source asks of the coordinator (its Mac's daemon and acpmux).
    public struct Hooks {
        /// `agent-session-start` for this tab; `homeConfirmed` once the person said yes to
        /// starting in the home folder itself; `start` the picks made before the first message
        /// (``AgentNewChatChoices/start(_:)``: empty when nothing was picked, the Mac's own start).
        public var startWith: @MainActor (_ homeConfirmed: Bool, _ start: AgentChatStart) async throws -> AppTabStartResult
        /// The bound session's source, where the queued messages go.
        public var sessionSource: @MainActor (_ session: String) -> (any AgentSessionSource)?
        /// Waits, bounded, until the Mac can take a start again; false when it did not come back.
        public var waitForMac: @MainActor () async -> Bool
        /// The Mac's choices for the tab's new chat (``NewChatPicker/Read``). nil: no picker.
        public var choices: NewChatPicker.Read?
        /// Records the person's Trust Folder for `cwd` on the Mac, where its start reads it
        /// (``LiveWorkspaceCreationBackend/trustAppTabFolder(_:tabID:macID:homeConfirmed:)``), as the
        /// Mac's pane does for its own trust question; `homeConfirmed` once the person said yes to
        /// starting in the home folder itself. nil: the folder's start comes back untrusted.
        public var trust: (@MainActor (_ cwd: String, _ homeConfirmed: Bool) async throws -> Void)?
        /// Whether the person marked `cwd` Don't Trust (the Mac's own decision, read where its start
        /// reads it): the question then says so (the Mac's receipt) and still offers Trust Folder.
        /// nil, or a read that fails: the plain question.
        public var markedUntrusted: (@MainActor (_ cwd: String) async -> Bool)?
        /// The person may choose the folder the chat starts in before its first message (the
        /// composer's folder chip, ``AgentClientIntent/setFolder(_:)``): the start sends
        /// ``StartOnSendAgentSource/chosenFolder`` as `agent-session-start`'s `cwd`.
        public var choosesFolder = false

        public init(startWith: @escaping @MainActor (_ homeConfirmed: Bool, _ start: AgentChatStart) async throws -> AppTabStartResult,
                    sessionSource: @escaping @MainActor (_ session: String) -> (any AgentSessionSource)?,
                    waitForMac: @escaping @MainActor () async -> Bool,
                    choices: NewChatPicker.Read? = nil,
                    trust: (@MainActor (_ cwd: String, _ homeConfirmed: Bool) async throws -> Void)? = nil,
                    markedUntrusted: (@MainActor (_ cwd: String) async -> Bool)? = nil) {
            self.startWith = startWith
            self.sessionSource = sessionSource
            self.waitForMac = waitForMac
            self.choices = choices
            self.trust = trust
            self.markedUntrusted = markedUntrusted
        }

        /// A start that takes no picks (a source with no picker).
        public init(start: @escaping @MainActor (_ homeConfirmed: Bool) async throws -> AppTabStartResult,
                    sessionSource: @escaping @MainActor (_ session: String) -> (any AgentSessionSource)?,
                    waitForMac: @escaping @MainActor () async -> Bool) {
            self.init(startWith: { homeConfirmed, _ in try await start(homeConfirmed) },
                      sessionSource: sessionSource, waitForMac: waitForMac)
        }
    }

    /// A message waiting for the chat to start.
    struct Waiting: Equatable {
        var text: String
        var attachments: [AgentAttachment]
        var promptID: String
        var at: Date
        var turnID: String { "start-\(promptID)" }
    }

    enum Phase: Equatable {
        case idle
        case starting
        case waitingForMac
        case askingHome(cwd: String, askID: String)
        /// `marked`: the person marked the folder Don't Trust (the question is the Mac's receipt).
        case askingTrust(cwd: String, askID: String, marked: Bool)
        case bound(session: String)
    }

    public let summary: AgentSessionSummary
    let macName: String
    /// Whether the Mac may start a tab's chat from the phone, read at each Send (its daemon may
    /// answer, or be updated, after the chat opened). False only for a Mac known to be older than
    /// `agent-session-start-app-tab-v1`: a message comes back after Send with "Update cmux on
    /// <Mac>…" (nothing shows before it). A Mac not heard from yet is asked.
    private let isSupported: @MainActor () -> Bool
    var supported: Bool { isSupported() }
    private let hooks: Hooks
    /// How many times the start waits for the Mac before the messages come back.
    public var macWaits = 20

    private(set) var waiting: [Waiting] = []
    private(set) var phase: Phase = .idle
    private var running: Task<Void, Never>?
    private var continuations: [AsyncStream<AgentSessionEvent>.Continuation] = []
    private var asks = 0
    /// The person said yes to "Start in your home folder?"; every later start says so.
    private var homeConfirmed = false
    /// Folders whose trust question the person answered here: a start the Mac still finds
    /// untrusted after that comes back instead of asking again.
    private var trustAnswered: Set<String> = []
    /// The bound session's source, kept until the rebuilt chat holds it.
    private var handedTo: (any AgentSessionSource)?
    /// The composer's picker before the first message, with the Mac's choices; nil without
    /// ``Hooks/choices``. The first message starts the chat with its picks.
    let picker: NewChatPicker?
    /// Picks made while the start ran: they go to the started chat after its first messages.
    private var latePicks: [AgentClientIntent] = []
    /// The folder the composer's folder chip chose before the first message; nil: the tab's own
    /// (``summary``'s `cwd`). Read by ``Hooks/startWith``'s owner for `agent-session-start`'s `cwd`.
    public private(set) var chosenFolder: String?

    /// The folder chip's event: the folder the first message starts in, while it can still change.
    private var folderEvent: AgentSessionEvent? {
        guard hooks.choosesFolder, phase == .idle, waiting.isEmpty else { return nil }
        return .newChatFolder(chosenFolder ?? summary.cwd)
    }

    public init(summary: AgentSessionSummary, macName: String?, supported: @escaping @MainActor () -> Bool, hooks: Hooks) {
        self.summary = summary
        self.macName = macName ?? summary.macName
        self.isSupported = supported
        self.hooks = hooks
        picker = hooks.choices.map { NewChatPicker(read: $0) }
        picker?.onChange = { [weak self] events in
            guard let self else { return }
            if case .bound = self.phase { return }
            self.emit(.batch(events))
        }
    }

    public convenience init(summary: AgentSessionSummary, macName: String?, supported: Bool, hooks: Hooks) {
        self.init(summary: summary, macName: macName, supported: { supported }, hooks: hooks)
    }

    isolated deinit {
        for continuation in continuations { continuation.finish() }
    }

    public var isOffline: Bool { phase == .waitingForMac }
    public var awaitsFirstPrompt: Bool { false }

    public var artifactSource: any ArtifactSource {
        LinkFileArtifactSource(macName: summary.macName, baseDirectory: summary.cwd) { nil }
    }

    /// The working row's words now.
    var label: String? {
        switch phase {
        case .starting: AgentStartCopy.starting(summary.agentName)
        case .waitingForMac: AgentStartCopy.waiting(macName)
        case .idle, .askingHome, .askingTrust, .bound: nil
        }
    }

    public func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
        continuations.append(continuation)
        // A reader that comes later (the chat reopened) sees what is waiting now.
        // Nothing before the first message: an older Mac answers that message (``enqueue``), not
        // the open chat (Aziz, I51: no "hasn't started" notice, ever).
        picker?.start()
        var replay: [AgentSessionEvent] = picker?.events ?? []
        if let folderEvent { replay.append(folderEvent) }
        for (index, prompt) in waiting.enumerated() { replay += opened(prompt, at: index) }
        if let ask = openAsk { replay.append(.permissionRequest(ask)) }
        if !replay.isEmpty { continuation.yield(.batch(replay)) }
        return stream
    }

    public func send(_ intent: AgentClientIntent) {
        if case .bound(let session) = phase, let target = handedTo ?? hooks.sessionSource(session) {
            // Started: anything more goes to the chat itself (the store rebuilds on it soon).
            target.send(intent)
            return
        }
        switch intent {
        case .prompt(let text, let attachments, _, let promptID, _):
            enqueue(Waiting(text: text, attachments: attachments, promptID: promptID, at: Date()))
        case .respondPermission(let permissionID, let optionID):
            switch phase {
            case .askingHome(_, let askID) where askID == permissionID:
                answerHome(askID: askID, start: optionID == Self.useHomeOptionID)
            case .askingTrust(let cwd, let askID, _) where askID == permissionID:
                answerTrust(cwd: cwd, askID: askID, trust: optionID == Self.trustOptionID)
            default:
                return
            }
        case .removeQueued(let promptID):
            guard let index = waiting.firstIndex(where: { $0.promptID == promptID }), index > 0 else { return }
            waiting.remove(at: index)
            emit(.dequeued(promptId: promptID))
        case .editQueued(let promptID, let text):
            guard let index = waiting.firstIndex(where: { $0.promptID == promptID }), index > 0 else { return }
            waiting[index].text = text
            emit(.queueUpdated(promptId: promptID, text: text))
        case .cancel:
            running?.cancel()
            running = nil
            giveBack(AgentStartCopy.stopped)
        case .setHarness:
            // Only before the start: once it runs, the chat's agent is the one it started (the
            // composer opens a new chat on another).
            guard phase == .idle else {
                emit(.clientError(AgentStartCopy.busy(summary.agentName)))
                return
            }
            picker?.pick(intent)
        case .setFolder(let path):
            // Only before the start, as the Mac's folder chip: once it runs, the chat's folder is
            // the one it started in.
            guard hooks.choosesFolder, phase == .idle, waiting.isEmpty else { return }
            chosenFolder = path
            emit(.newChatFolder(path))
        case .setModel, .setMode, .setConfigOption:
            // Before the start: the first message runs with it. While it starts: the started chat
            // gets it after its first messages.
            guard picker?.pick(intent) == true else { return }
            if phase != .idle { latePicks.append(intent) }
        default:
            emit(.clientError(AgentStartCopy.busy(summary.agentName)))
        }
    }

    // MARK: Starting

    private func enqueue(_ prompt: Waiting) {
        // The same message sent again (its reply lost) is the one already waiting.
        guard !waiting.contains(where: { $0.promptID == prompt.promptID }) else { return }
        guard supported else {
            // The chat's one line after Send, the draft back in the composer (as I17's refused tabs).
            startLog.info("not started: the Mac's daemon is older than the phone's start")
            emit(.promptNotSent(text: prompt.text, attachments: prompt.attachments, promptID: prompt.promptID,
                                reason: AgentStartCopy.update(macName)))
            return
        }
        waiting.append(prompt)
        TabLaunchTrace.shared.mark(summary.id, "send")
        startLog.info("first message: starting the chat on the Mac (\(self.waiting.count, privacy: .public) waiting)")
        if waiting.count == 1, phase == .idle { phase = .starting }
        emit(.batch(opened(prompt, at: waiting.count - 1)))
        guard openAsk == nil else { return }
        kick()
    }

    /// The events that show a waiting message: the first as the chat's opening turn, running
    /// with the start's words; the rest in the queue under it.
    private func opened(_ prompt: Waiting, at index: Int) -> [AgentSessionEvent] {
        guard index == 0 else { return [.queued(text: prompt.text, promptId: prompt.promptID, position: index - 1)] }
        return [
            .userMessage(text: prompt.text, promptId: prompt.promptID, turnId: prompt.turnID, attachments: prompt.attachments, at: prompt.at),
            .turnStarted(turnId: prompt.turnID, at: prompt.at),
            .startState(turnId: prompt.turnID, label: label),
        ]
    }

    private func kick() {
        guard running == nil else { return }
        // Holds the source until the start ends: the chat may be rebuilt under it (the Mac's
        // tree lists the binding before the start's answer), and the messages still go.
        running = Task { await self.run() }
    }

    private func run() async {
        defer { running = nil }
        var waits = 0
        while !waiting.isEmpty, !Task.isCancelled {
            setPhase(.starting)
            let result: AppTabStartResult
            do {
                result = try await hooks.startWith(homeConfirmed, picker?.chatStart ?? AgentChatStart())
            } catch {
                startLog.error("start refused: \(UserFacingError.message(error), privacy: .public)")
                giveBack(AgentStartCopy.failed(refusal(error)))
                return
            }
            if Task.isCancelled { return }
            switch result {
            case .bound(let session):
                handOver(to: session)
                return
            case .untrusted(let cwd):
                // The Mac's own trust question, answered here (T45, Aziz: "Everything
                // should be allowed by default"): no trip to the Mac to trust a folder.
                guard hooks.trust != nil, !trustAnswered.contains(cwd) else {
                    giveBack(AgentStartCopy.notTrusted(Self.folderName(cwd)))
                    return
                }
                // The Mac refuses an unknown folder and one the person marked Don't Trust alike.
                // The Mac's pane asks both, the marked one as its receipt with Trust Folder still
                // offered (webviews TrustAsk): so does the phone (T45 review).
                let marked = await hooks.markedUntrusted?(cwd) == true
                if Task.isCancelled { return }
                asks += 1
                let askID = "folder-trust-\(asks)"
                setPhase(.askingTrust(cwd: cwd, askID: askID, marked: marked))
                emit(.permissionRequest(trustAsk(cwd: cwd, id: askID, marked: marked)))
                return
            case .homeUnconfirmed(let cwd):
                if homeConfirmed {
                    // Said yes already and the Mac still asks: say so rather than ask forever.
                    giveBack(AgentStartCopy.failed(AgentStartCopy.homeTitle))
                    return
                }
                asks += 1
                let askID = "folder-home-\(asks)"
                setPhase(.askingHome(cwd: cwd, askID: askID))
                emit(.permissionRequest(homeAsk(cwd: cwd, id: askID)))
                return
            case .unsupported:
                giveBack(AgentStartCopy.update(macName))
                return
            case .offline:
                waits += 1
                if waits > macWaits {
                    giveBack(AgentStartCopy.offline(macName))
                    return
                }
                setPhase(.waitingForMac)
                _ = await hooks.waitForMac()
            }
        }
    }

    /// The chat started: the waiting messages go to it, oldest first, each under its own id.
    private func handOver(to session: String) {
        setPhase(.bound(session: session))
        guard let target = hooks.sessionSource(session) else {
            giveBack(AgentStartCopy.failed(session))
            return
        }
        handedTo = target
        let sending = waiting
        waiting = []
        startLog.info("chat started, \(sending.count, privacy: .public) message(s) to it")
        for prompt in sending {
            target.send(.prompt(text: prompt.text, attachments: prompt.attachments, steer: false,
                                promptID: prompt.promptID, resend: false))
        }
        // Picks made while it started: the first messages ran with the ones before; these follow.
        for intent in latePicks { target.send(intent) }
        latePicks = []
        if let first = sending.first { emit(.startState(turnId: first.turnID, label: nil)) }
    }

    private func answerHome(askID: String, start: Bool) {
        emit(.permissionDecision(permissionId: askID, optionId: start ? Self.useHomeOptionID : Self.dontStartOptionID))
        guard start else {
            giveBack(AgentStartCopy.homeDeclined)
            return
        }
        homeConfirmed = true
        setPhase(.starting)
        kick()
    }

    /// The person answered the folder trust question: Trust Folder records it on the Mac, then
    /// the start runs again; Not Now (or a refused answer) brings the messages back.
    private func answerTrust(cwd: String, askID: String, trust: Bool) {
        emit(.permissionDecision(permissionId: askID, optionId: trust ? Self.trustOptionID : Self.notNowOptionID))
        trustAnswered.insert(cwd)
        guard trust, let record = hooks.trust else {
            giveBack(AgentStartCopy.notTrusted(Self.folderName(cwd)))
            return
        }
        setPhase(.starting)
        running = Task {
            do {
                try await record(cwd, self.homeConfirmed)
            } catch {
                self.running = nil
                // Not recorded (refused, or the line was coming back): the next message asks again.
                self.trustAnswered.remove(cwd)
                startLog.error("trust refused: \(UserFacingError.message(error), privacy: .public)")
                // The Mac's own refusal, as it comes; one of this iPhone's agent chats (removed
                // from the Mac, its cmux older) in the phone's words, naming the chat's Mac.
                self.giveBack(AgentStartCopy.failed(self.refusal(error)))
                return
            }
            self.running = nil
            // Stopped while the answer went: the messages came back already.
            if Task.isCancelled { return }
            self.kick()
        }
    }

    /// Why the Mac refused, said with the message that comes back: the phone's own sentence when
    /// the Mac refuses this iPhone's agent chats (``AgentStartCopy/refusal(_:mac:)``, naming this
    /// chat's Mac), else the error's own.
    private func refusal(_ error: any Error) -> String {
        AgentStartCopy.refusal((error as? AcpmuxConnection.RPCError)?.reason, mac: macName) ?? UserFacingError.message(error)
    }

    /// The question open in the chat now, if any.
    private var openAsk: ACPPermissionRequest? {
        switch phase {
        case .askingHome(let cwd, let askID): homeAsk(cwd: cwd, id: askID)
        case .askingTrust(let cwd, let askID, let marked): trustAsk(cwd: cwd, id: askID, marked: marked)
        case .idle, .starting, .waitingForMac, .bound: nil
        }
    }

    /// Every waiting message back to the composer with `reason`; the opening turn ends failed.
    private func giveBack(_ reason: String) {
        startLog.info("not started, \(self.waiting.count, privacy: .public) message(s) back: \(reason, privacy: .private)")
        let back = waiting
        waiting = []
        setPhase(.idle)
        guard let first = back.first else {
            emit(.clientError(reason))
            return
        }
        // The messages leave the transcript (they never ran), then come back to the composer
        // with why: the store's not-sent banner, no failed turn whose Retry has no chat to ask.
        emit(.startWithdrawn(turnId: first.turnID, promptIDs: back.map(\.promptID)))
        for prompt in back {
            emit(.promptNotSent(text: prompt.text, attachments: prompt.attachments, promptID: prompt.promptID, reason: reason))
        }
    }

    private func setPhase(_ phase: Phase) {
        guard self.phase != phase else { return }
        self.phase = phase
        if let first = waiting.first { emit(.startState(turnId: first.turnID, label: label)) }
    }

    private func emit(_ event: AgentSessionEvent) {
        for continuation in continuations { continuation.yield(event) }
    }

    // MARK: The home folder and folder trust asks

    static let useHomeOptionID = "use-home"
    static let dontStartOptionID = "dont-start"
    static let trustOptionID = "trust"
    static let notNowOptionID = "not-now"

    /// The folder's own name, as the messages name it.
    static func folderName(_ cwd: String) -> String {
        let folder = (cwd as NSString).lastPathComponent
        return folder.isEmpty ? cwd : folder
    }

    /// "Trust this folder?", the Mac pane's question before an agent starts in a folder nobody
    /// answered for: Trust Folder (allow once) or Not Now (reject once), as the Mac's card. A
    /// folder the person marked Don't Trust (`marked`) says so first, as the Mac's receipt, with
    /// the same answers: Trust Folder records `trusted` over it.
    func trustAsk(cwd: String, id: String, marked: Bool = false) -> ACPPermissionRequest {
        let body = marked ? AgentStartCopy.markedBody : AgentStartCopy.trustBody
        let heading = marked ? AgentStartCopy.markedTitle(Self.folderName(cwd)) : AgentStartCopy.trustTitle
        let call = ACPToolCall(id: id, title: body, kind: .other, status: .pending,
                               content: [.content(.text(body))], locations: [.init(path: cwd)])
        return ACPPermissionRequest(id: id, toolCall: call, options: [
            ACPPermissionOption(id: Self.trustOptionID, name: AgentStartCopy.trustFolder, kind: .allowOnce),
            ACPPermissionOption(id: Self.notNowOptionID, name: AgentStartCopy.notNow, kind: .rejectOnce),
        ], cwd: cwd, heading: heading)
    }

    /// "Start in your home folder?", the Mac's own question before a chat starts there.
    func homeAsk(cwd: String, id: String) -> ACPPermissionRequest {
        let call = ACPToolCall(id: id, title: AgentStartCopy.homeBody, kind: .other, status: .pending,
                               content: [.content(.text(AgentStartCopy.homeBody))], locations: [.init(path: cwd)])
        return ACPPermissionRequest(id: id, toolCall: call, options: [
            ACPPermissionOption(id: Self.useHomeOptionID, name: AgentStartCopy.useHome, kind: .allowOnce),
            ACPPermissionOption(id: Self.dontStartOptionID, name: AgentStartCopy.dontStart, kind: .rejectOnce),
        ], cwd: cwd, heading: AgentStartCopy.homeTitle)
    }
}
