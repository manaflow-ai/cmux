import AppKit
import Foundation
import MessagesLabHome
import Observation

/// Interactive state machine for the Chief Thinking & Burst Lab.
/// Drives all 5 Liquid Glass thinking prototypes, live elapsed timers,
/// completed-turn trace preservation, and all 3 burst-texting strategies.
@MainActor
@Observable
final class ChiefThinkingBurstLabStore {
    var selectedStyle: HomeThinkingPresentationStyle {
        didSet {
            HomeThinkingPresentationPreferences.shared.selectedStyle = selectedStyle
        }
    }

    var layoutMode: LabLayoutMode = .sideBySide
    var burstMode: LabBurstMode = .instantStartMidTurnSteer
    var appearanceMode: LabAppearanceMode = .system {
        didSet { onAppearanceChange?(appearanceMode) }
    }

    var messages: [LabMessage] = []
    var activeTrace: LabTurnTrace?
    var composerText: String = ""
    var now: Date = Date()
    /// Incremented whenever the transcript grows so all 5 side-by-side panes scroll in lockstep.
    var scrollVersion: Int = 0

    /// Expanded in-place traces, keyed by style and trace (`"2:<trace>"`): the orb's card, the shelf's list.
    /// A live trace keeps its key when its reply lands, so an open card stays open across the hand-off.
    var expandedKeys: Set<String> = []

    /// Active coalesce countdown state (`Typing-Aware Coalesce (800ms)`).
    var isCoalescing: Bool = false
    var coalescedBurstMessageIDs: [UUID] = []
    var coalesceStatusText: String = ""
    var coalesceRemainingMs: Int = 0
    var userIsActivelyTyping: Bool = false

    /// Currently inspected trace & optional focused step for the floating `NSPanel`.
    var inspectedTraceID: UUID?
    var focusedStepID: UUID?

    /// Total bursts/messages metrics for quick visual feedback in the lab.
    var activeBurstGroupID: UUID?
    var lastUserSendTime: Date?

    @ObservationIgnored var onAppearanceChange: ((LabAppearanceMode) -> Void)?
    @ObservationIgnored var onOpenInspector: ((UUID, UUID?) -> Void)?
    @ObservationIgnored var onCloseInspector: (() -> Void)?

    func bumpScroll() {
        scrollVersion &+= 1
    }

    @ObservationIgnored private var tickTimer: Timer?
    @ObservationIgnored private var coalesceDeadline: Date?
    @ObservationIgnored private var activeTurnTask: Task<Void, Never>?
    @ObservationIgnored private var scriptedDemoTask: Task<Void, Never>?
    @ObservationIgnored private var steerTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var pendingSteerTexts: [(id: UUID, text: String)] = []
    @ObservationIgnored private var currentTurnTexts: [String] = []
    @ObservationIgnored private var turnSequence: Int = 0

    init(
        style: HomeThinkingPresentationStyle = HomeThinkingPresentationPreferences.shared.selectedStyle,
        burstMode: LabBurstMode = .instantStartMidTurnSteer
    ) {
        self.selectedStyle = style
        self.burstMode = burstMode
        seedInitialConversation()
    }

    func tearDown() {
        tickTimer?.invalidate()
        tickTimer = nil
        activeTurnTask?.cancel()
        activeTurnTask = nil
        scriptedDemoTask?.cancel()
        scriptedDemoTask = nil
        cancelSteerTasks()
        onCloseInspector?()
    }

    private func cancelSteerTasks() {
        for task in steerTasks { task.cancel() }
        steerTasks.removeAll()
    }

    // MARK: - Seeded realistic Chief transcript

    func reset() {
        activeTurnTask?.cancel()
        activeTurnTask = nil
        scriptedDemoTask?.cancel()
        scriptedDemoTask = nil
        cancelSteerTasks()
        pendingSteerTexts.removeAll()
        currentTurnTexts.removeAll()
        activeTrace = nil
        isCoalescing = false
        coalescedBurstMessageIDs.removeAll()
        coalesceDeadline = nil
        coalesceStatusText = ""
        coalesceRemainingMs = 0
        activeBurstGroupID = nil
        lastUserSendTime = nil
        expandedKeys.removeAll()
        inspectedTraceID = nil
        focusedStepID = nil
        stopClockIfIdle()
        onCloseInspector?()
        seedInitialConversation()
        bumpScroll()
    }

    private func seedInitialConversation() {
        let base = Date().addingTimeInterval(-95)
        let seededTrace = makeSeededCompletedTrace(at: base.addingTimeInterval(2))
        let groupID = UUID()
        messages = [
            LabMessage(
                role: .user,
                text: "Check PR #78112 and see if any local worktrees conflict before we spin up Codex.",
                timestamp: base,
                burstGroupID: groupID,
                deliveryState: .delivered
            ),
            LabMessage(
                role: .chief,
                text: "PR #78112 touches only MessagesLabHome and CmuxNextHome — no overlap with your active picker or onboarding worktrees. I spawned Codex in an isolated worktree to add the regression test.",
                timestamp: base.addingTimeInterval(7.4),
                completedTrace: seededTrace
            ),
        ]
    }

    private func makeSeededCompletedTrace(at start: Date) -> LabTurnTrace {
        let steps: [LabTraceStep] = [
            LabTraceStep(
                kind: .thought,
                title: "Planning check across memory, worktrees, and PR #78112",
                target: "Turn plan",
                toolName: "Thinking",
                thoughtDetail: "Check active project constraints first, list local worktrees to avoid touching sibling branches, inspect PR #78112 diff, then spawn Codex if clear.",
                inputPreview: "user_ask: Check PR #78112 + local worktree overlap + spawn Codex",
                outputPreview: "Plan: 1) memory/projects.md 2) cmux workspace list 3) gh pr view 78112 4) spawn codex",
                status: .completed,
                startedAt: start,
                duration: 0.6
            ),
            LabTraceStep(
                kind: .memory,
                title: "Reading memory/projects.md",
                target: "memory/projects.md",
                toolName: "read_file",
                inputPreview: "path: chief/memory/projects.md",
                outputPreview: "Active worktrees: chief-picker-opus, chief-picker-fable, chief-onboarding-autopick (do not touch)",
                status: .completed,
                startedAt: start.addingTimeInterval(0.6),
                duration: 0.8
            ),
            LabTraceStep(
                kind: .workspace,
                title: "Listing 6 workspaces",
                target: "6 active workspaces",
                toolName: "cmux workspace list",
                inputPreview: "cmux workspace list --json",
                outputPreview: "6 workspaces clean: home, chief-picker-opus, chief-picker-fable, chief-onboarding-autopick, chief-compactor-fix, chief-onboarding-simplify",
                status: .completed,
                startedAt: start.addingTimeInterval(1.4),
                duration: 1.1
            ),
            LabTraceStep(
                kind: .github,
                title: "Checking PR #78112",
                target: "manaflow-ai/cmux#78112",
                toolName: "gh pr view 78112",
                inputPreview: "gh pr view 78112 --json title,files,statusCheckRollup",
                outputPreview: "PR #78112 · 4 files in MessagesLabHome/Cmux · Azure build green · 0 conflicts",
                status: .completed,
                startedAt: start.addingTimeInterval(2.5),
                duration: 1.6
            ),
            LabTraceStep(
                kind: .codex,
                title: "Spawning Codex",
                target: "worktree pr-78112-test",
                toolName: "spawn_agent",
                inputPreview: "harness: codex · worktree: pr-78112-test · task: add HomeLiveLine receipt test",
                outputPreview: "Started workspace agent-codex-78112 (PID 41892, isolated branch)",
                status: .completed,
                startedAt: start.addingTimeInterval(4.1),
                duration: 1.3
            ),
        ]
        return LabTurnTrace(
            id: UUID(),
            startedAt: start,
            completedAt: start.addingTimeInterval(5.4),
            steps: steps,
            currentThought: "All four checks are clean; summarizing the diff and Codex handoff.",
            ackLine: "Checking PR #78112…",
            plannedStepCount: 4,
            foldedMessageCount: 0,
            isCompleted: true
        )
    }

    // MARK: - Trace lookup & inspector

    func trace(for id: UUID) -> LabTurnTrace? {
        if let activeTrace, activeTrace.id == id {
            return activeTrace
        }
        return messages.first(where: { $0.completedTrace?.id == id })?.completedTrace
    }

    var currentInspectedTrace: LabTurnTrace? {
        if let inspectedTraceID, let found = trace(for: inspectedTraceID) {
            return found
        }
        return activeTrace ?? messages.last(where: { $0.completedTrace != nil })?.completedTrace
    }

    func inspectTrace(_ traceID: UUID, focusStep stepID: UUID? = nil) {
        inspectedTraceID = traceID
        focusedStepID = stepID
        onOpenInspector?(traceID, stepID)
    }

    static func expansionKey(_ style: HomeThinkingPresentationStyle, _ traceID: UUID) -> String {
        "\(style.rawValue):\(traceID.uuidString)"
    }

    func isExpanded(_ style: HomeThinkingPresentationStyle, _ traceID: UUID) -> Bool {
        expandedKeys.contains(Self.expansionKey(style, traceID))
    }

    func toggleExpanded(_ style: HomeThinkingPresentationStyle, _ traceID: UUID) {
        let key = Self.expansionKey(style, traceID)
        if expandedKeys.contains(key) {
            expandedKeys.remove(key)
        } else {
            expandedKeys.insert(key)
        }
    }

    /// Messages held in the coalesce window right now.
    var heldMessageCount: Int { coalescedBurstMessageIDs.count }

    // MARK: - Style switching

    func selectStyle(_ style: HomeThinkingPresentationStyle) {
        selectedStyle = style
        HomeThinkingPresentationPreferences.shared.selectForLiveTranscript(style)
    }

    func stepStyle(_ offset: Int) {
        let all = HomeThinkingPresentationStyle.allCases
        guard let idx = all.firstIndex(of: selectedStyle) else { return }
        let next = (idx + offset + all.count) % all.count
        selectedStyle = all[next]
    }

    // MARK: - Zero-latency optimistic composer & burst handling

    func composerTextDidChange(_ newText: String) {
        composerText = newText
        let typing = !newText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        userIsActivelyTyping = typing
        if isCoalescing, typing {
            // Reset the 800ms window while Lawrence keeps typing message 2/3/4.
            coalesceDeadline = Date().addingTimeInterval(0.80)
            let count = coalescedBurstMessageIDs.count
            coalesceStatusText = "Listening… \(count) \(count == 1 ? "message" : "messages") · typing next"
            coalesceRemainingMs = 800
        }
    }

    @discardableResult
    func sendDraft() -> Bool {
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        // Instant 0ms clear before dispatching turn logic so rapid Enter mashes never stall.
        composerText = ""
        userIsActivelyTyping = false
        sendUserMessage(trimmed)
        return true
    }

    func sendUserMessage(_ text: String) {
        let now = Date()
        self.now = now
        let withinBurstWindow = lastUserSendTime.map { now.timeIntervalSince($0) < 45 } ?? false
        let groupID = (withinBurstWindow ? activeBurstGroupID : nil) ?? UUID()
        activeBurstGroupID = groupID
        lastUserSendTime = now

        let initialDelivery: LabDeliveryState
        if burstMode == .typingAwareCoalesce && activeTrace == nil {
            initialDelivery = .listening(count: coalescedBurstMessageIDs.count + 1)
        } else {
            initialDelivery = .delivered
        }

        let message = LabMessage(
            role: .user,
            text: text,
            timestamp: now,
            burstGroupID: groupID,
            deliveryState: initialDelivery
        )
        // 0ms optimistic bubble placement.
        messages.append(message)
        bumpScroll()

        routeIncomingBurstMessage(message)
    }

    private func routeIncomingBurstMessage(_ message: LabMessage) {
        switch burstMode {
        case .typingAwareCoalesce:
            if activeTrace != nil {
                // Already executing a turn: fold seamlessly at the next safe tool boundary.
                steerIntoRunningTurn(message)
            } else {
                coalescedBurstMessageIDs.append(message.id)
                currentTurnTexts.append(message.text)
                let count = coalescedBurstMessageIDs.count
                for id in coalescedBurstMessageIDs {
                    updateMessageDelivery(id: id, to: .listening(count: count))
                }
                isCoalescing = true
                coalesceDeadline = Date().addingTimeInterval(0.80)
                coalesceRemainingMs = 800
                coalesceStatusText = count == 1
                    ? "Listening… 1 message"
                    : "Listening… \(count) messages"
                ensureClockRunning()
            }

        case .instantStartMidTurnSteer:
            if activeTrace != nil {
                steerIntoRunningTurn(message)
            } else {
                currentTurnTexts = [message.text]
                startChiefTurn(for: currentTurnTexts, ack: instantAckLine(for: message.text), isReplan: false)
            }

        case .immediateReplan:
            if activeTrace != nil {
                replanRunningTurn(with: message)
            } else {
                currentTurnTexts = [message.text]
                startChiefTurn(for: currentTurnTexts, ack: instantAckLine(for: message.text), isReplan: false)
            }
        }
    }

    private func steerIntoRunningTurn(_ message: LabMessage) {
        pendingSteerTexts.append((id: message.id, text: message.text))
        currentTurnTexts.append(message.text)
        let pendingCount = pendingSteerTexts.count
        if var trace = activeTrace {
            trace.foldedMessageCount += 1
            trace.currentThought = pendingCount == 1
                ? "Incorporating your follow-up note at the next tool boundary…"
                : "Incorporating your \(pendingCount) new messages into this reply…"
            trace.ackLine = "Steered · \(pendingCount) follow-up \(pendingCount == 1 ? "note" : "notes") queued"
            activeTrace = trace
        }
        // Mirror optchat-chief/src/brain/steer.rs: fold cleanly at the next safe tool boundary (~260ms).
        let messageID = message.id
        let messageText = message.text
        let targetTraceID = activeTrace?.id
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(260)) // wakeup-allow: interactive lab simulated tool-boundary steer delay
            guard !Task.isCancelled,
                  let self,
                  var trace = self.activeTrace,
                  trace.id == targetTraceID,
                  !trace.isCompleted else { return }
            self.updateMessageDelivery(id: messageID, to: .foldedIntoReply)
            let steerStep = LabTraceStep(
                kind: .steer,
                title: "Folded follow-up into running turn",
                target: messageText,
                toolName: "brain.steer",
                thoughtDetail: "Message injected via steerOnly at tool boundary — running tools preserved.",
                inputPreview: "steerOnly: \"\(messageText)\"",
                outputPreview: "Accepted into active session context (0 cancelled tools)",
                status: .completed,
                startedAt: Date(),
                duration: 0.2
            )
            trace.steps.append(steerStep)
            trace.plannedStepCount = max(trace.plannedStepCount, trace.toolSteps.count)
            self.activeTrace = trace
            self.bumpScroll()
        }
        steerTasks.append(task)
    }

    private func replanRunningTurn(with message: LabMessage) {
        currentTurnTexts.append(message.text)
        updateMessageDelivery(id: message.id, to: .triggeredReplan)
        let preserved = activeTrace?.steps.filter { $0.status == .completed } ?? []
        activeTurnTask?.cancel()
        activeTurnTask = nil
        cancelSteerTasks()
        pendingSteerTexts.removeAll()

        let replanStart = activeTrace?.startedAt ?? Date()
        let replanNote = LabTraceStep(
            kind: .steer,
            title: "Updating plan with your latest note",
            target: message.text,
            toolName: "brain.replan",
            thoughtDetail: "Interrupted cleanly between tool boundaries; kept \(preserved.count) completed tool results.",
            inputPreview: "latest_note: \"\(message.text)\" · preserved_steps: \(preserved.count)",
            outputPreview: "Plan updated without re-running finished tools",
            status: .completed,
            startedAt: Date(),
            duration: 0.2
        )
        let carriedSteps = preserved + [replanNote]
        startChiefTurn(
            for: currentTurnTexts,
            ack: "Updating plan with your latest note…",
            isReplan: true,
            carriedSteps: carriedSteps,
            originalStart: replanStart
        )
    }

    private func flushCoalescedBurst() {
        guard isCoalescing else { return }
        let ids = coalescedBurstMessageIDs
        let texts = currentTurnTexts
        isCoalescing = false
        coalesceDeadline = nil
        coalesceRemainingMs = 0
        coalesceStatusText = ""
        coalescedBurstMessageIDs.removeAll()
        for id in ids {
            updateMessageDelivery(id: id, to: .delivered)
        }
        guard !texts.isEmpty else {
            stopClockIfIdle()
            return
        }
        let ack = texts.count > 1
            ? "Got all \(texts.count) messages — checking context…"
            : instantAckLine(for: texts[0])
        startChiefTurn(for: texts, ack: ack, isReplan: false)
    }

    // MARK: - Chief Turn Simulation (All Thinking States + Tool Calls)

    private func startChiefTurn(
        for texts: [String],
        ack: String,
        isReplan: Bool,
        carriedSteps: [LabTraceStep] = [],
        originalStart: Date? = nil
    ) {
        activeTurnTask?.cancel()
        turnSequence += 1
        let myTurn = turnSequence
        let start = originalStart ?? Date()
        now = Date()

        let script = buildToolScript(for: texts, isReplan: isReplan, alreadyDone: carriedSteps.count)
        let initialThought = script.first?.thoughtDetail ?? "Understanding your request and gathering workspace context…"

        let trace = LabTurnTrace(
            id: UUID(),
            startedAt: start,
            completedAt: nil,
            steps: carriedSteps,
            currentThought: initialThought,
            ackLine: ack,
            plannedStepCount: carriedSteps.filter(\.kind.isToolCall).count + script.filter(\.kind.isToolCall).count,
            foldedMessageCount: max(0, texts.count - 1),
            isCompleted: false
        )
        activeTrace = trace
        ensureClockRunning()
        bumpScroll()

        activeTurnTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for planned in script {
                guard !Task.isCancelled, self.turnSequence == myTurn else { return }
                let stepStart = Date()
                var runningStep = LabTraceStep(
                    kind: planned.kind,
                    title: planned.title,
                    target: planned.target,
                    toolName: planned.toolName,
                    thoughtDetail: planned.thoughtDetail,
                    inputPreview: planned.inputPreview,
                    outputPreview: "Running…",
                    status: .running,
                    startedAt: stepStart,
                    duration: 0
                )
                if var live = self.activeTrace {
                    live.steps.append(runningStep)
                    if let thought = planned.thoughtDetail {
                        live.currentThought = thought
                    }
                    live.ackLine = planned.title + "…"
                    self.activeTrace = live
                    self.bumpScroll()
                }

                try? await Task.sleep(for: .milliseconds(planned.delayMs)) // wakeup-allow: interactive lab simulated step duration
                guard !Task.isCancelled, self.turnSequence == myTurn else { return }

                let elapsed = Date().timeIntervalSince(stepStart)
                runningStep.status = .completed
                runningStep.duration = max(0.2, elapsed)
                runningStep.outputPreview = planned.outputPreview

                if var live = self.activeTrace,
                   let idx = live.steps.firstIndex(where: { $0.id == runningStep.id }) {
                    live.steps[idx] = runningStep
                    self.activeTrace = live
                }
            }

            guard !Task.isCancelled, self.turnSequence == myTurn, var finished = self.activeTrace else { return }
            let end = Date()
            finished.completedAt = end
            finished.isCompleted = true
            finished.currentThought = "All checks finished — posting final answer."

            // Mark any pending steered messages as folded before landing the reply.
            for item in self.pendingSteerTexts {
                self.updateMessageDelivery(id: item.id, to: .foldedIntoReply)
            }
            self.pendingSteerTexts.removeAll()

            let replyText = self.composeChiefReply(for: self.currentTurnTexts, trace: finished, burstMode: self.burstMode)
            let chiefMessage = LabMessage(
                role: .chief,
                text: replyText,
                timestamp: end,
                completedTrace: finished
            )
            self.activeTrace = nil
            self.cancelSteerTasks()
            self.messages.append(chiefMessage)
            self.currentTurnTexts.removeAll()
            self.stopClockIfIdle()
            self.bumpScroll()
        }
    }

    // MARK: - 1-Click Scripted Demos

    func runMultiToolTurnDemo() {
        scriptedDemoTask?.cancel()
        if activeTrace != nil || isCoalescing {
            activeTurnTask?.cancel()
            activeTurnTask = nil
            cancelSteerTasks()
            pendingSteerTexts.removeAll()
            activeTrace = nil
            isCoalescing = false
            coalesceDeadline = nil
            coalescedBurstMessageIDs.removeAll()
            currentTurnTexts.removeAll()
        }
        sendUserMessage("Check PR #78112, list active workspaces, and spin up Codex on the failing test.")
    }

    func runFourMessageBurstDemo() {
        scriptedDemoTask?.cancel()
        if activeTrace != nil || isCoalescing {
            activeTurnTask?.cancel()
            activeTurnTask = nil
            cancelSteerTasks()
            pendingSteerTexts.removeAll()
            activeTrace = nil
            isCoalescing = false
            coalesceDeadline = nil
            coalescedBurstMessageIDs.removeAll()
            currentTurnTexts.removeAll()
        }
        let burst = [
            "hey check PR #78112",
            "also see which workspaces are dirty",
            "don’t touch chief-picker-opus",
            "ping me once Codex starts",
        ]
        scriptedDemoTask = Task { @MainActor [weak self] in
            guard let self else { return }
            for (index, text) in burst.enumerated() {
                guard !Task.isCancelled else { return }
                self.sendUserMessage(text)
                if index < burst.count - 1 {
                    try? await Task.sleep(for: .milliseconds(240)) // wakeup-allow: interactive lab scripted 4-message burst cadence
                }
            }
        }
    }

    // MARK: - Display clock (active only while work or coalesce runs)

    private func ensureClockRunning() {
        guard tickTimer == nil else { return }
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] t in // wakeup-allow: live elapsed clock active only during lab turns
            guard self != nil else { return t.invalidate() }
            Task { @MainActor [weak self] in self?.handleTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopClockIfIdle() {
        guard activeTrace == nil, !isCoalescing else { return }
        tickTimer?.invalidate()
        tickTimer = nil
    }

    private func handleTick() {
        let current = Date()
        now = current
        if var trace = activeTrace, let idx = trace.steps.lastIndex(where: { $0.status == .running }) {
            trace.steps[idx].duration = max(0, current.timeIntervalSince(trace.steps[idx].startedAt))
            activeTrace = trace
        }
        if isCoalescing, let deadline = coalesceDeadline {
            let remaining = deadline.timeIntervalSince(current)
            if remaining <= 0 {
                flushCoalescedBurst()
            } else {
                coalesceRemainingMs = Int((remaining * 1000).rounded(.up))
            }
        }
    }

    private func updateMessageDelivery(id: UUID, to state: LabDeliveryState) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[idx].deliveryState = state
    }

    private func instantAckLine(for text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("pr") || lower.contains("78112") {
            return "Got it — checking PR #78112…"
        }
        if lower.contains("workspace") || lower.contains("dirty") {
            return "Got it — checking workspaces…"
        }
        if lower.contains("codex") || lower.contains("agent") {
            return "Got it — preparing Codex…"
        }
        return "Got it — reading project context…"
    }

    private struct PlannedStep {
        let kind: LabStepKind
        let title: String
        let target: String
        let toolName: String
        let thoughtDetail: String?
        let inputPreview: String
        let outputPreview: String
        let delayMs: Int
    }

    private func buildToolScript(for texts: [String], isReplan: Bool, alreadyDone: Int) -> [PlannedStep] {
        let joined = texts.joined(separator: " · ")
        var list: [PlannedStep] = []
        if !isReplan {
            list.append(
                PlannedStep(
                    kind: .thought,
                    title: "Thinking",
                    target: texts.count > 1 ? "\(texts.count) burst messages" : "Current ask",
                    toolName: "Thinking",
                    thoughtDetail: texts.count > 1
                        ? "Synthesizing all \(texts.count) rapid texts into one tool plan so we don’t duplicate work."
                        : "Reading memory and live workspace state before touching PR #78112.",
                    inputPreview: joined,
                    outputPreview: "Plan ready: memory -> workspaces -> PR #78112 -> Codex",
                    delayMs: 520
                )
            )
        }
        if alreadyDone < 2 {
            list.append(
                PlannedStep(
                    kind: .memory,
                    title: "Reading memory/projects.md",
                    target: "memory/projects.md",
                    toolName: "read_file",
                    thoughtDetail: "Checking saved constraints and protected worktrees in Chief memory.",
                    inputPreview: "path: chief/memory/projects.md",
                    outputPreview: "Protected worktrees: chief-picker-opus, chief-picker-fable, chief-onboarding-autopick",
                    delayMs: 780
                )
            )
        }
        if alreadyDone < 3 {
            list.append(
                PlannedStep(
                    kind: .workspace,
                    title: "Listing 6 workspaces",
                    target: "6 active workspaces",
                    toolName: "cmux workspace list",
                    thoughtDetail: "Checking which local workspaces have uncommitted edits.",
                    inputPreview: "cmux workspace list --status",
                    outputPreview: "6 workspaces inspected · chief-picker-opus untouched · 1 dirty scratch tab",
                    delayMs: 920
                )
            )
        }
        list.append(
            PlannedStep(
                kind: .github,
                title: "Checking PR #78112",
                target: "manaflow-ai/cmux#78112",
                toolName: "gh pr view 78112",
                thoughtDetail: "Inspecting PR #78112 checks and diff before starting Codex.",
                inputPreview: "gh pr view 78112 --json state,mergeable,statusCheckRollup",
                outputPreview: "OPEN · mergeable · 1 flaky Swift test in HomeLiveLineTests",
                delayMs: 1050
            )
        )
        list.append(
            PlannedStep(
                kind: .codex,
                title: "Spawning Codex",
                target: "isolated worktree",
                toolName: "spawn_agent",
                thoughtDetail: "Launching Codex in a fresh worktree while keeping chief-picker-opus untouched.",
                inputPreview: "harness: codex · isolated_worktree: true · prompt: fix HomeLiveLineTests flake",
                outputPreview: "Codex running in cmux workspace codex-78112 (attached to PR #78112)",
                delayMs: 880
            )
        )
        return list
    }

    private func composeChiefReply(for texts: [String], trace: LabTurnTrace, burstMode: LabBurstMode) -> String {
        let count = max(1, texts.count)
        let toolCount = trace.toolSteps.count
        if count > 1 {
            switch burstMode {
            case .typingAwareCoalesce:
                return "Handled all \(count) messages in one unified turn (\(toolCount) tools, 0 cancelled calls). PR #78112 is mergeable aside from one flaky test, chief-picker-opus stayed untouched, and Codex is running now."
            case .instantStartMidTurnSteer:
                return "Started immediately on your first text and folded \(count - 1) follow-up messages mid-turn without interrupting running tools. PR #78112 is checked, workspaces are clear, and Codex has started."
            case .immediateReplan:
                return "Pivoted cleanly between tool boundaries while keeping finished results. Checked PR #78112, left chief-picker-opus untouched, and spawned Codex on the failing test."
            }
        }
        return "Done — checked PR #78112 and all 6 workspaces. No conflicting edits on your sibling branches, and Codex is running in an isolated worktree now."
    }
}
