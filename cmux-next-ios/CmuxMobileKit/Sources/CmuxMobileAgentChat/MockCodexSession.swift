// DEBUG and Demo builds only: mock content is never compiled into Production.
#if DEBUG
import CmuxMobileModel
import Foundation

/// An offline mock Codex chat (harness `codex-mock`): the phone's own stress fleet's chats
/// (Settings > Developer > Stress). It opens on a few finished turns, then, while `autoTurns`,
/// starts turns of its own at random, as a busy agent does, and runs the person's prompts.
/// Turns come from ``MockCodexTurns``; no model, no network. Timing goes through `sleep` so
/// tests run it instantly.
@MainActor
public final class MockCodexSession: AgentSessionSource {
    public let summary: AgentSessionSummary
    let sleep: @Sendable (Duration) async throws -> Void
    private let autoTurns: Bool
    private let historyTurns: Int
    private var rng: StressRandom
    private var continuation: AsyncStream<AgentSessionEvent>.Continuation?
    private var running: Task<Void, Never>?
    private var auto: Task<Void, Never>?
    private var queued: [(id: String, text: String)] = []
    private var pendingPermissionID: String?
    private var permissionWaiter: CheckedContinuation<Bool, Never>?
    private var turnCount = 0
    private var batch: [AgentSessionEvent]?
    /// Events sent before anyone reads the chat, delivered with its first batch.
    private var early: [AgentSessionEvent] = []
    /// What the replayed turns are made to show, in turn: every kind, a plain turn, a failure,
    /// an approval, a long answer, a web search.
    static let historyForces = ["mock:all", "", "mock:error", "mock:approval", "mock:long", "mock:web"]
    static let model = ACPModelInfo(id: "gpt-5.5-codex-mock", name: "GPT-5.5 Codex (mock)")

    public init(summary: AgentSessionSummary, autoTurns: Bool = true, historyTurns: Int = 6,
                sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) {
        self.summary = summary
        self.autoTurns = autoTurns
        self.historyTurns = historyTurns
        self.sleep = sleep
        var seed: UInt64 = 1469598103934665603
        for byte in summary.id.utf8 { seed = (seed ^ UInt64(byte)) &* 1099511628211 }
        rng = StressRandom(seed: seed)
    }

    isolated deinit {
        running?.cancel()
        auto?.cancel()
        continuation?.finish()
    }

    public func events() -> AsyncStream<AgentSessionEvent> {
        let (stream, continuation) = AsyncStream<AgentSessionEvent>.makeStream(bufferingPolicy: .unbounded)
        self.continuation = continuation
        batch = []
        emit(.modelsAvailable([Self.model], current: Self.model.id))
        emit(.modesAvailable([ACPMode(id: "read-only", name: "Read only"), ACPMode(id: "auto", name: "Auto"),
                              ACPMode(id: "full-access", name: "Full access")], current: "auto"))
        if !summary.name.isEmpty { emit(.update(.sessionInfo(title: summary.name))) }
        replayHistory()
        // A row the list shows as asking permission opens on that approval, as a real one does.
        if summary.status == .waiting { startTurn(summary.name.isEmpty ? "Push the branch" : summary.name, promptID: "p-waiting", force: "mock:approval mock:quick") }
        continuation.yield(.batch((batch ?? []) + early))
        early = []
        batch = nil
        if autoTurns { startAutoTurns() }
        return stream
    }

    public func send(_ intent: AgentClientIntent) {
        switch intent {
        case .prompt(let text, _, let steer, _, _):
            let id = UUID().uuidString
            if running != nil, !steer {
                queued.append((id, text))
                emit(.queued(text: text, promptId: id, position: queued.count))
            } else {
                startTurn(text, promptID: id)
            }
        case .cancel:
            running?.cancel()
            answerPermission(allowed: false, optionID: nil)
        case .respondPermission(let id, let optionID):
            guard id == pendingPermissionID else { return }
            let allowed = optionID.map { $0.hasPrefix("accept") } ?? false
            answerPermission(allowed: allowed, optionID: optionID)
        case .removeQueued(let id):
            queued.removeAll { $0.id == id }
            emit(.dequeued(promptId: id))
        case .setMode(let id):
            emit(.update(.currentMode(id)))
        case .setModel:
            emit(.modelsAvailable([Self.model], current: Self.model.id))
        default:
            emit(.clientError("The mock Codex does not do that."))
        }
    }

    // MARK: Turns

    func emit(_ event: AgentSessionEvent) {
        if batch != nil {
            batch?.append(event)
        } else if let continuation {
            continuation.yield(event)
        } else {
            early.append(event)
        }
    }

    private func replayHistory() {
        let start = Date().addingTimeInterval(-Double(historyTurns) * 300)
        for index in 0..<historyTurns {
            let turnID = "h\(index)"
            let at = start.addingTimeInterval(Double(index) * 300)
            let prompt = StressMockPlan.prompts[rng.below(StressMockPlan.prompts.count)]
            emit(.userMessage(text: prompt, promptId: "p-\(turnID)", turnId: turnID, attachments: [], at: at))
            emit(.turnStarted(turnId: turnID, at: at))
            var shape = MockCodexTurns.Shape.pick(&rng, prompt: prompt + " " + Self.historyForces[index % Self.historyForces.count])
            shape.longSections = min(shape.longSections, 2)
            let (steps, error) = MockCodexTurns.steps(turnID: turnID, prompt: prompt, shape: shape, rng: &rng)
            for step in steps {
                switch step {
                case .event(let event): emit(event)
                case .wait: break
                case .approval(let request, let allow, let deny):
                    // An earlier approval, answered: mostly allowed.
                    let allowed = index % 3 != 2
                    emit(.permissionRequest(request))
                    emit(.permissionDecision(permissionId: request.id, optionId: allowed ? "accept" : "decline"))
                    for event in allowed ? allow : deny { emit(event) }
                }
            }
            emit(.turnResult(turnId: turnID, status: error == nil ? .completed : .failed, errorText: error, at: at.addingTimeInterval(40)))
        }
    }

    /// While the chat is open: an idle chat starts a turn every few seconds.
    private func startAutoTurns() {
        let sleep = self.sleep
        let seed = UInt64(summary.id.count) &+ 7
        auto = Task { [weak self] in
            var gaps = StressRandom(seed: seed)
            while !Task.isCancelled {
                // Holds no reference while it waits, so a closed chat goes away.
                do { try await sleep(.milliseconds(3000 + gaps.below(7000))) } catch { return }
                guard let self else { return }
                if self.running == nil, self.pendingPermissionID == nil {
                    let prompt = StressMockPlan.prompts[self.rng.below(StressMockPlan.prompts.count)]
                    self.startTurn(prompt, promptID: UUID().uuidString)
                }
            }
        }
    }

    /// `force`: `mock:` words that shape the turn without showing in the prompt.
    private func startTurn(_ text: String, promptID: String, force: String = "") {
        turnCount += 1
        let turnID = "t\(turnCount)-\(promptID.prefix(4))"
        emit(.userMessage(text: text, promptId: promptID, turnId: turnID, attachments: [], at: Date()))
        emit(.turnStarted(turnId: turnID, at: Date()))
        let shape = MockCodexTurns.Shape.pick(&rng, prompt: text + " " + force)
        let (steps, error) = MockCodexTurns.steps(turnID: turnID, prompt: text, shape: shape, rng: &rng)
        running = Task { [weak self] in
            guard let self else { return }
            var status: AgentTurn.Status = error == nil ? .completed : .failed
            do {
                for step in steps { try await self.play(step) }
            } catch {
                status = .cancelled
            }
            self.emit(.turnResult(turnId: turnID, status: status, errorText: status == .failed ? error : nil, at: Date()))
            self.running = nil
            if !self.queued.isEmpty {
                let next = self.queued.removeFirst()
                self.emit(.dequeued(promptId: next.id))
                self.startTurn(next.text, promptID: next.id)
            }
        }
    }

    private func play(_ step: MockCodexTurns.Step) async throws {
        switch step {
        case .event(let event):
            emit(event)
        case .wait(let ms):
            try await sleep(.milliseconds(ms))
        case .approval(let request, let allow, let deny):
            pendingPermissionID = request.id
            emit(.permissionRequest(request))
            let allowed = await withCheckedContinuation { self.permissionWaiter = $0 }
            try Task.checkCancellation()
            for event in allowed ? allow : deny { emit(event) }
        }
    }

    private func answerPermission(allowed: Bool, optionID: String?) {
        guard let id = pendingPermissionID else { return }
        emit(.permissionDecision(permissionId: id, optionId: optionID))
        pendingPermissionID = nil
        permissionWaiter?.resume(returning: allowed)
        permissionWaiter = nil
    }
}
#endif
