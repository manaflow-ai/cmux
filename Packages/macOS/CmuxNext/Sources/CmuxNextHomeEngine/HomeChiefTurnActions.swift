public import CmuxHomeCore
import CmuxNextActions
public import CmuxNextDaemon
public import CmuxNextHome

/// Presents the brain's owner controls in the existing transcript button and menu.
/// Eligibility and reopening messages belong to Rust; this only follows visible snapshots.
@MainActor
public final class HomeChiefTurnActions {
    private weak var transcript: HomeNativeTranscriptView?
    private var control: HomeChiefTurnControl?
    private var working = false
    private var sequence: Seq = 0
    private var generation = 0
    private var stopped = false
    private var inFlight = false

    public var onStopFailure: ((HomeChiefEngineError) -> Void)?
    /// The app's Chief Homes (``HomeChiefHomes/turnActions(for:)``): Stop and the pill's Start now row run its
    /// registry's actions. Nil: neither.
    private weak var homes: HomeChiefHomes?

    public convenience init(transcript: HomeNativeTranscriptView) {
        self.init(transcript: transcript, homes: nil)
    }

    init(transcript: HomeNativeTranscriptView, homes: HomeChiefHomes?) {
        self.transcript = transcript
        self.homes = homes
        transcript.onContinue = { [weak self] in self?.continueTurn() }
        // The stop button (a click, Esc, Cmd-.) runs the shared stop action (HomeChiefActions in the App).
        if let homes {
            transcript.onStop = { [weak homes] in _ = homes?.registry?.perform("home.stopChief", invocation: ActionInvocation(origin: .user)) }
        }
    }

    /// This Home's transcript and its Chief control while it can start a queued agent (a Chief of this Mac or
    /// a paired server); nil otherwise.
    var startingChief: (transcript: HomeNativeTranscriptView, control: HomeChiefTurnControl)? {
        guard let transcript, let control else { return nil }
        return (transcript, control)
    }

    public func update(control: HomeChiefTurnControl, isChief: Bool, working: Bool, sequence: Seq) {
        // Rust's `chief_engine.turnUpdate`: a change of snapshot ends the stopped turn's generation.
        let available = isChief && !control.isHosted
        let step: UpdateStep = chiefEngineRule(
            "turnUpdate",
            UpdateInput(sequence: Int64(clamping: self.sequence), working: self.working, stopped: stopped, generation: generation,
                        hadControl: self.control != nil, named: self.control?.named, isChief: isChief, isHosted: control.isHosted,
                        nextSequence: Int64(clamping: sequence), nextWorking: working, nextNamed: control.named, inFlight: inFlight),
            fallback: UpdateStep(generation: generation + 1, stopped: false))
        generation = step.generation
        stopped = step.stopped
        self.sequence = sequence
        self.working = working
        self.control = available ? control : nil
        transcript?.onChiefRetry = self.control == nil ? nil : { [weak self] message in self?.retry(message) }
        // `/` lists this Chief's skills when its host runs here: it reads the same folders (slash_skills.rs).
        transcript?.slashSkillsHome = self.control?.brainHome
        // Start now on a queued agent's pill card: this chat's own Chief starts it past the cap.
        transcript?.onStartAgent = self.control.map { control in { peer in await control.startNow(peer) == nil } }
        // Its menu's Start now is the registered action's row, on this chat's Chief.
        let conversation = transcript?.conversationID.rawValue ?? ""
        transcript?.startAgentMenuItem = { [weak homes] peer in
            homes?.registry?.makeContextMenuItem(for: HomeChiefHomes.startQueuedAgent, in: .agentChat,
                                                 arguments: ["agent": .string(peer), "conversation": .string(conversation)])
        }
        refresh()
    }

    private func refresh() {
        transcript?.continueAvailable = control != nil && stopped && !working && !inFlight
    }

    public func stop(onFailure: ((HomeChiefEngineError) -> Void)? = nil) {
        guard let control, !inFlight else { return }
        inFlight = true
        let generation = generation
        // task-owner: one stop request; ends with the daemon response
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { inFlight = false; refresh() }
            let answer = await control.stopResult()
            var failure: HomeChiefEngineError?
            var flag: Bool?
            switch answer {
            case .success(let value): flag = value
            case .failure(let error): failure = error
            }
            let outcome = self.outcome("turnStopOutcome", began: generation, failed: failure != nil, flag: flag, reason: nil)
            stopped = outcome.stopped
            if outcome.reportFailure, let failure {
                onFailure?(failure)
                self.onStopFailure?(failure)
            }
        }
    }

    public func stopAll() async -> Result<ChiefStopAll, HomeChiefEngineError> {
        guard let control, !inFlight else { return .failure(.other("Chief control is busy")) }
        inFlight = true
        defer { inFlight = false; refresh() }
        let answer = await control.stopAll()
        if case .success(let result) = answer, result.stopped { stopped = true }
        if case .failure(let error) = answer { onStopFailure?(error) }
        return answer
    }

    private func continueTurn() {
        guard let control, transcript?.continueAvailable == true, !inFlight else { return }
        inFlight = true
        refresh()
        let generation = generation
        // task-owner: one continue request; ends with the daemon response
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { inFlight = false; refresh() }
            let answer = await control.continueTurn()
            switch answer {
            case .success(let result):
                stopped = outcome("turnContinueOutcome", began: generation, failed: false, flag: result.continued, reason: result.reason).stopped
            case .failure:
                stopped = outcome("turnContinueOutcome", began: generation, failed: true, flag: nil, reason: nil).stopped
            }
        }
    }

    /// Rust's `chief_engine.turnStopOutcome` / `turnContinueOutcome`: what an answer changes (nothing, from an earlier generation).
    private func outcome(_ op: String, began: Int, failed: Bool, flag: Bool?, reason: String?) -> OutcomeStep {
        chiefEngineRule(op, OutcomeInput(began: began, generation: generation, stopped: stopped, failed: failed, flag: flag, reason: reason,
                                         hasControl: control != nil, working: working, inFlight: inFlight),
                        fallback: OutcomeStep(stopped: stopped, reportFailure: false))
    }

    private func retry(_ message: MessageID) {
        guard let control else { return }
        // task-owner: one retry request; ends with the daemon response
        Task { @MainActor in _ = await control.retryChief(message: message.rawValue) }
    }
}

private nonisolated struct UpdateInput: Encodable {
    var sequence: Int64
    var working: Bool
    var stopped: Bool
    var generation: Int
    var hadControl: Bool
    var named: String?
    var isChief: Bool
    var isHosted: Bool
    var nextSequence: Int64
    var nextWorking: Bool
    var nextNamed: String?
    var inFlight: Bool
}

private nonisolated struct UpdateStep: Decodable {
    var generation: Int
    var stopped: Bool
}

private nonisolated struct OutcomeInput: Encodable {
    var began: Int
    var generation: Int
    var stopped: Bool
    var failed: Bool
    var flag: Bool?
    var reason: String?
    var hasControl: Bool
    var working: Bool
    var inFlight: Bool
}

private nonisolated struct OutcomeStep: Decodable {
    var stopped: Bool
    var reportFailure: Bool
}
