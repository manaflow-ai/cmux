import AppKit
import Foundation
import SwiftUI

/// The burst hold and the turn: what happens between a send and Chief's reply.
extension ChiefThinkingBurstLabStore {
    // MARK: - Coalesce

    func hold(_ message: LabMessage, sentAt: Date) {
        heldMessageIDs.append(message.id)
        turnTexts.append(message.text)
        let count = heldMessageIDs.count
        animate {
            if activeTrace == nil {
                activeTrace = LabTurnTrace(
                    id: UUID(), startedAt: sentAt, completedAt: nil,
                    steps: [listenStep(count: count, startedAt: sentAt)],
                    thought: "Holding for your next message.",
                    plannedToolCount: 4, absorbedCount: 1
                )
            } else if let index = activeTrace?.steps.firstIndex(where: { $0.kind == .listen }) {
                activeTrace?.steps[index].ledgerLabel = "listening · \(count) messages"
                activeTrace?.steps[index].input = "\(count) messages held"
                activeTrace?.absorbedCount = count
                activeTrace?.thought = "Holding \(count) messages until you pause."
            }
            scrollVersion &+= 1
        }
        startClock()
        armHold()
    }

    func listenStep(count: Int, startedAt: Date) -> LabTraceStep {
        LabTraceStep(
            id: UUID(), kind: .listen, title: "Listening",
            ledgerLabel: count == 1 ? "listening · 1 message" : "listening · \(count) messages",
            pillLabel: "hold", stageLabel: "Listening", toolName: "coalesce 800ms",
            thought: "Holding the turn while you may still be typing.",
            input: "\(count) messages held", output: "Running…",
            status: .running, startedAt: startedAt, duration: 0
        )
    }

    func armHold() {
        holdDeadline = Date().addingTimeInterval(Self.holdWindow)
        holdTask?.cancel()
        holdTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(Self.holdWindow * 1000)))
            guard !Task.isCancelled else { return }
            self?.releaseHold()
        }
    }

    func releaseHold() {
        guard isHolding else { return }
        let ids = heldMessageIDs
        heldMessageIDs.removeAll()
        holdTask = nil
        let released = Date()
        now = released
        animate {
            holdDeadline = nil
            for id in ids { setDelivery(id, .delivered) }
            if let index = activeTrace?.steps.firstIndex(where: { $0.kind == .listen }),
               let started = activeTrace?.steps[index].startedAt {
                activeTrace?.steps[index].status = .completed
                activeTrace?.steps[index].duration = released.timeIntervalSince(started)
                activeTrace?.steps[index].output = "Started one turn for \(ids.count) \(ids.count == 1 ? "message" : "messages")"
            }
        }
        startTurn(sentAt: released)
    }

    // MARK: - The turn

    func startTurn(sentAt: Date) {
        turnSequence += 1
        let turn = turnSequence
        let script = makeScript(messageCount: turnTexts.count)
        if activeTrace == nil {
            animate {
                activeTrace = LabTurnTrace(
                    id: UUID(), startedAt: sentAt, completedAt: nil, steps: [],
                    thought: script.first?.thought ?? "",
                    plannedToolCount: script.count(where: { $0.kind.isToolCall }),
                    absorbedCount: turnTexts.count
                )
                scrollVersion &+= 1
            }
        }
        startClock()
        turnTask?.cancel()
        turnTask = Task { @MainActor [weak self] in
            await self?.run(script, turn: turn)
        }
    }

    func isCurrent(_ turn: Int) -> Bool {
        !Task.isCancelled && turnSequence == turn && activeTrace != nil
    }

    func run(_ script: [PlannedStep], turn: Int) async {
        var queue = script
        while !queue.isEmpty {
            guard isCurrent(turn) else { return }
            let planned = queue.removeFirst()
            let step = LabTraceStep(
                id: UUID(), kind: planned.kind, title: planned.title, ledgerLabel: planned.ledgerLabel,
                pillLabel: planned.pillLabel, stageLabel: planned.stageLabel, toolName: planned.toolName,
                thought: planned.thought, input: planned.input, output: "Running…",
                status: .running, startedAt: Date(), duration: 0
            )
            animate {
                activeTrace?.steps.append(step)
                if let thought = planned.thought { activeTrace?.thought = thought }
                scrollVersion &+= 1
            }

            try? await Task.sleep(for: .milliseconds(planned.durationMs))
            guard isCurrent(turn) else { return }

            let ended = Date()
            now = ended
            animate {
                if let index = activeTrace?.steps.firstIndex(where: { $0.id == step.id }) {
                    activeTrace?.steps[index].status = .completed
                    activeTrace?.steps[index].duration = ended.timeIntervalSince(step.startedAt)
                    activeTrace?.steps[index].output = planned.output
                }
            }
            // The tool boundary: the only place a follow-up enters the turn.
            if !pendingFollowUps.isEmpty {
                queue.insert(contentsOf: absorbFollowUps(), at: 0)
            }
        }
        guard isCurrent(turn) else { return }
        finishTurn()
    }

    /// Folds the queued follow-ups into the running turn. Replan answers with one more planning step.
    func absorbFollowUps() -> [PlannedStep] {
        let items = pendingFollowUps
        pendingFollowUps.removeAll()
        let isReplan = burstMode == .immediateReplan
        let quote = items.count == 1 ? "“\(items[0].text)”" : "\(items.count) follow-ups"
        let step = LabTraceStep(
            id: UUID(), kind: isReplan ? .replan : .steer,
            title: isReplan ? "Replanned around your note" : "Folded in your follow-up",
            ledgerLabel: isReplan ? "replan · \(quote)" : "follow-up · \(quote)",
            pillLabel: isReplan ? "replan" : "follow-up",
            stageLabel: isReplan ? "Replanning" : "Folding in",
            toolName: isReplan ? "brain.replan" : "brain.steer",
            thought: isReplan
                ? "Kept every finished call and rebuilt the rest of the plan."
                : "Read at the tool boundary. No running call was cut.",
            input: items.map { "“\($0.text)”" }.joined(separator: "\n"),
            output: isReplan ? "Plan rebuilt · 0 calls repeated" : "Accepted into the running turn · 0 calls cut",
            status: .completed, startedAt: Date(), duration: 0.1
        )
        let flash = LabFoldFlash(id: UUID(), count: items.count, isReplan: isReplan)
        animate {
            for item in items { setDelivery(item.id, isReplan ? .replanned : .folded) }
            activeTrace?.absorbedCount += items.count
            activeTrace?.steps.append(step)
            foldFlash = flash
            scrollVersion &+= 1
        }
        flashTask?.cancel()
        flashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled, let self, self.foldFlash?.id == flash.id else { return }
            self.animate { self.foldFlash = nil }
        }
        guard isReplan else { return [] }
        return [
            PlannedStep(
                kind: .thought, title: "Replanning", ledgerLabel: "replan", pillLabel: "plan",
                stageLabel: "Replanning", toolName: "thinking",
                thought: "Reworking the plan around \(quote) and keeping the finished calls.",
                input: items.map(\.text).joined(separator: " · "),
                output: "Plan updated", durationMs: 450
            ),
        ]
    }

    func finishTurn() {
        guard var finished = activeTrace else { return }
        let ended = Date()
        now = ended
        finished.completedAt = ended
        finished.thought = "Every call finished. Posting the answer."
        let reply = LabMessage(
            role: .chief,
            text: replyText(messageCount: finished.absorbedCount, toolCount: finished.toolSteps.count),
            timestamp: ended,
            completedTrace: finished
        )
        turnTexts.removeAll()
        turnTask = nil
        flashTask?.cancel()
        animate(LabMotion.settle) {
            activeTrace = nil
            foldFlash = nil
            messages.append(reply)
            scrollVersion &+= 1
        }
        stopClockIfIdle()
    }

    func setDelivery(_ id: UUID, _ state: LabDeliveryState) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[index].delivery = state
    }
}
