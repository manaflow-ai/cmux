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
/// - A folder no agent was trusted in yet asks "Trust <folder>?" in the chat (the permission
///   bar), answered with `acp.trust.set` as the Mac's pane does; Trust starts again.
/// - The Mac offline: the messages wait ("Waiting for <Mac>…") and go once it is back. A start
///   that fails, Don't Trust, Stop, or a Mac too old to start it: every waiting message comes
///   back to the composer with why. None is ever dropped.
@MainActor
public final class StartOnSendAgentSource: AgentSessionSource {
    /// What the source asks of the coordinator (its Mac's daemon and acpmux).
    public struct Hooks {
        /// `agent-session-start` for this tab; `homeConfirmed` once the person said yes to
        /// starting in the home folder itself.
        public var start: @MainActor (_ homeConfirmed: Bool) async throws -> AppTabStartResult
        /// The person's trust answer for a folder.
        public var trust: @MainActor (_ cwd: String, _ trusted: Bool) async throws -> Void
        /// The bound session's source, where the queued messages go.
        public var sessionSource: @MainActor (_ session: String) -> (any AgentSessionSource)?
        /// Waits, bounded, until the Mac can take a start again; false when it did not come back.
        public var waitForMac: @MainActor () async -> Bool

        public init(start: @escaping @MainActor (_ homeConfirmed: Bool) async throws -> AppTabStartResult,
                    trust: @escaping @MainActor (_ cwd: String, _ trusted: Bool) async throws -> Void,
                    sessionSource: @escaping @MainActor (_ session: String) -> (any AgentSessionSource)?,
                    waitForMac: @escaping @MainActor () async -> Bool) {
            self.start = start
            self.trust = trust
            self.sessionSource = sessionSource
            self.waitForMac = waitForMac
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
        case askingTrust(cwd: String, askID: String)
        case askingHome(cwd: String, askID: String)
        case bound(session: String)
    }

    public let summary: AgentSessionSummary
    let macName: String
    /// The Mac starts a tab's chat from the phone (`agent-session-start-app-tab-v1`); false: an
    /// older Mac, whose first message still comes from cmux there (the old banner, drafts kept).
    let supported: Bool
    private let hooks: Hooks
    /// How many times the start waits for the Mac before the messages come back.
    public var macWaits = 20

    private(set) var waiting: [Waiting] = []
    private(set) var phase: Phase = .idle
    private var running: Task<Void, Never>?
    private var continuations: [AsyncStream<AgentSessionEvent>.Continuation] = []
    private var trustAsks = 0
    /// The person said yes to "Start in your home folder?"; every later start says so.
    private var homeConfirmed = false
    /// The bound session's source, kept until the rebuilt chat holds it.
    private var handedTo: (any AgentSessionSource)?

    public init(summary: AgentSessionSummary, macName: String?, supported: Bool, hooks: Hooks) {
        self.summary = summary
        self.macName = macName ?? summary.macName
        self.supported = supported
        self.hooks = hooks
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
        case .idle, .askingTrust, .askingHome, .bound: nil
        }
    }

    public func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream()
        continuations.append(continuation)
        // A reader that comes later (the chat reopened) sees what is waiting now.
        var replay: [AgentSessionEvent] = []
        if !supported, waiting.isEmpty {
            replay.append(.clientError(AgentStartCopy.notStarted(agent: summary.agentName, mac: macName)))
        }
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
            case .askingTrust(let cwd, let askID) where askID == permissionID:
                answerTrust(cwd: cwd, askID: askID, trusted: optionID == Self.trustOptionID)
            case .askingHome(_, let askID) where askID == permissionID:
                answerHome(askID: askID, start: optionID == Self.useHomeOptionID)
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
        default:
            emit(.clientError(AgentStartCopy.busy(summary.agentName)))
        }
    }

    // MARK: Starting

    private func enqueue(_ prompt: Waiting) {
        // The same message sent again (its reply lost) is the one already waiting.
        guard !waiting.contains(where: { $0.promptID == prompt.promptID }) else { return }
        guard supported else {
            emit(.promptNotSent(text: prompt.text, attachments: prompt.attachments, promptID: prompt.promptID,
                                reason: AgentStartCopy.notStarted(agent: summary.agentName, mac: macName)))
            return
        }
        waiting.append(prompt)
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
                result = try await hooks.start(homeConfirmed)
            } catch {
                startLog.error("start refused: \(UserFacingError.message(error), privacy: .public)")
                giveBack(AgentStartCopy.failed(UserFacingError.message(error)))
                return
            }
            if Task.isCancelled { return }
            switch result {
            case .bound(let session):
                handOver(to: session)
                return
            case .untrusted(let cwd):
                trustAsks += 1
                let askID = "folder-trust-\(trustAsks)"
                setPhase(.askingTrust(cwd: cwd, askID: askID))
                emit(.permissionRequest(trustAsk(cwd: cwd, id: askID)))
                return
            case .homeUnconfirmed(let cwd):
                if homeConfirmed {
                    // Said yes already and the Mac still asks: say so rather than ask forever.
                    giveBack(AgentStartCopy.failed(AgentStartCopy.homeTitle))
                    return
                }
                trustAsks += 1
                let askID = "folder-home-\(trustAsks)"
                setPhase(.askingHome(cwd: cwd, askID: askID))
                emit(.permissionRequest(homeAsk(cwd: cwd, id: askID)))
                return
            case .unsupported:
                giveBack(AgentStartCopy.notStarted(agent: summary.agentName, mac: macName))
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
        if let first = sending.first { emit(.startState(turnId: first.turnID, label: nil)) }
    }

    private func answerTrust(cwd: String, askID: String, trusted: Bool) {
        emit(.permissionDecision(permissionId: askID, optionId: trusted ? Self.trustOptionID : Self.dontTrustOptionID))
        let folder = (cwd as NSString).lastPathComponent
        setPhase(.starting)
        running = Task {
            do {
                try await hooks.trust(cwd, trusted)
            } catch {
                running = nil
                giveBack(AgentStartCopy.failed(UserFacingError.message(error)))
                return
            }
            running = nil
            if trusted { kick() } else { giveBack(AgentStartCopy.notTrusted(folder.isEmpty ? cwd : folder)) }
        }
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

    /// The question open in the chat now, if any.
    private var openAsk: ACPPermissionRequest? {
        switch phase {
        case .askingTrust(let cwd, let askID): trustAsk(cwd: cwd, id: askID)
        case .askingHome(let cwd, let askID): homeAsk(cwd: cwd, id: askID)
        case .idle, .starting, .waitingForMac, .bound: nil
        }
    }

    /// Every waiting message back to the composer with `reason`; the opening turn ends failed.
    private func giveBack(_ reason: String) {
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

    // MARK: The trust ask

    static let trustOptionID = "trust"
    static let dontTrustOptionID = "dont-trust"
    static let useHomeOptionID = "use-home"
    static let dontStartOptionID = "dont-start"

    /// "Start in your home folder?", the Mac's own question before a chat starts there.
    func homeAsk(cwd: String, id: String) -> ACPPermissionRequest {
        let call = ACPToolCall(id: id, title: AgentStartCopy.homeBody, kind: .other, status: .pending,
                               content: [.content(.text(AgentStartCopy.homeBody))], locations: [.init(path: cwd)])
        return ACPPermissionRequest(id: id, toolCall: call, options: [
            ACPPermissionOption(id: Self.useHomeOptionID, name: AgentStartCopy.useHome, kind: .allowOnce),
            ACPPermissionOption(id: Self.dontStartOptionID, name: AgentStartCopy.dontStart, kind: .rejectOnce),
        ], cwd: cwd, heading: AgentStartCopy.homeTitle)
    }

    /// "Trust <folder>?" as a permission ask on the chat's opening turn.
    func trustAsk(cwd: String, id: String) -> ACPPermissionRequest {
        let folder = (cwd as NSString).lastPathComponent
        let body = AgentStartCopy.trustBody(macName)
        let call = ACPToolCall(id: id, title: body, kind: .other, status: .pending, content: [.content(.text(body))],
                               locations: [.init(path: cwd)])
        return ACPPermissionRequest(id: id, toolCall: call, options: [
            ACPPermissionOption(id: Self.trustOptionID, name: AgentStartCopy.trust, kind: .allowOnce),
            ACPPermissionOption(id: Self.dontTrustOptionID, name: AgentStartCopy.dontTrust, kind: .rejectOnce),
        ], cwd: cwd, heading: AgentStartCopy.trustTitle(folder.isEmpty ? cwd : folder))
    }
}
