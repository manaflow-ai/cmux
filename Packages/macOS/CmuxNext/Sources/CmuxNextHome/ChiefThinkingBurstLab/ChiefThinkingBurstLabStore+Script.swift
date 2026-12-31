import AppKit
import Foundation
import SwiftUI

/// The scripted turn the lab plays, and the conversation it opens with.
extension ChiefThinkingBurstLabStore {
    // MARK: - Script

    struct PlannedStep {
        let kind: LabStepKind
        let title: String
        let ledgerLabel: String
        let pillLabel: String
        let stageLabel: String
        let toolName: String
        let thought: String?
        let input: String
        let output: String
        let durationMs: Int
    }

    func makeScript(messageCount: Int) -> [PlannedStep] {
        [
            PlannedStep(
                kind: .thought, title: "Planning", ledgerLabel: "plan", pillLabel: "plan",
                stageLabel: "Planning", toolName: "thinking",
                thought: messageCount > 1
                    ? "Folding your \(messageCount) messages into one plan so no call runs twice."
                    : "Reading memory and workspace state before touching PR #78112.",
                input: turnTexts.joined(separator: " · "),
                output: "Plan: memory, workspaces, PR #78112, Codex", durationMs: 500
            ),
            PlannedStep(
                kind: .memory, title: "Reading memory", ledgerLabel: "memory/projects.md", pillLabel: "memory",
                stageLabel: "Reading memory", toolName: "read_file",
                thought: "Checking which worktrees your notes mark as protected.",
                input: "path: memory/projects.md",
                output: "3 protected worktrees: chief-picker-opus, chief-picker-fable, chief-onboarding",
                durationMs: 600
            ),
            PlannedStep(
                kind: .workspace, title: "Listing workspaces", ledgerLabel: "workspaces (6)", pillLabel: "workspaces",
                stageLabel: "Listing workspaces", toolName: "cmux workspace list",
                thought: "Looking for uncommitted edits across your 6 workspaces.",
                input: "cmux workspace list --status",
                output: "6 workspaces · 1 dirty: scratch-notes · chief-picker-opus untouched",
                durationMs: 800
            ),
            PlannedStep(
                kind: .github, title: "Reading PR #78112", ledgerLabel: "PR #78112", pillLabel: "PR #78112",
                stageLabel: "Reading PR", toolName: "gh pr view 78112",
                thought: "Checking Lucas’s #78112 diff against your compactor fix.",
                input: "gh pr view 78112 --json state,mergeable,files,statusCheckRollup",
                output: "open · mergeable · 4 files · 1 flaky test: HomeLiveLineTests",
                durationMs: 1500
            ),
            PlannedStep(
                kind: .codex, title: "Starting Codex", ledgerLabel: "codex · pr-78112-fix", pillLabel: "Codex",
                stageLabel: "Running Codex", toolName: "spawn_agent",
                thought: "Starting Codex in its own worktree. chief-picker-opus stays untouched.",
                input: "harness: codex · worktree: pr-78112-fix · task: fix the HomeLiveLineTests flake",
                output: "Codex is running in workspace codex-78112",
                durationMs: 1000
            ),
        ]
    }

    func replyText(messageCount: Int, toolCount: Int) -> String {
        guard messageCount > 1 else {
            return "PR #78112 is mergeable apart from one flaky test in HomeLiveLineTests. All 6 workspaces are clean except scratch-notes, and Codex is fixing the flake in its own worktree."
        }
        switch burstMode {
        case .typingAwareCoalesce:
            return "Took your \(messageCount) messages as one ask. PR #78112 is mergeable apart from one flaky test, only scratch-notes is dirty, chief-picker-opus is untouched, and Codex just started on the flake."
        case .instantStartMidTurnSteer:
            return "Started on your first message and folded the next \(messageCount - 1) in between calls. PR #78112 is mergeable apart from one flaky test, only scratch-notes is dirty, chief-picker-opus is untouched, and Codex just started."
        case .immediateReplan:
            return "Replanned on each follow-up and kept every finished call. PR #78112 is mergeable apart from one flaky test, only scratch-notes is dirty, chief-picker-opus is untouched, and Codex just started."
        }
    }

    // MARK: - Seed

    func seedConversation() {
        let asked = Date().addingTimeInterval(-95)
        messages = [
            LabMessage(
                role: .user,
                text: "Is anything in my worktrees going to conflict with PR #78112?",
                timestamp: asked, burstGroupID: UUID(), delivery: .delivered
            ),
            LabMessage(
                role: .chief,
                text: "No. #78112 only touches MessagesLabHome and CmuxNextHome, and none of your 6 workspaces has edits there.",
                timestamp: asked.addingTimeInterval(3.9),
                completedTrace: seededTrace(startedAt: asked)
            ),
        ]
    }

    func seededTrace(startedAt start: Date) -> LabTurnTrace {
        var offset: TimeInterval = 0
        let steps = makeScript(messageCount: 1).dropLast().map { planned -> LabTraceStep in
            let duration = TimeInterval(planned.durationMs) / 1000
            defer { offset += duration }
            return LabTraceStep(
                id: UUID(), kind: planned.kind, title: planned.title, ledgerLabel: planned.ledgerLabel,
                pillLabel: planned.pillLabel, stageLabel: planned.stageLabel, toolName: planned.toolName,
                thought: planned.thought,
                input: planned.kind == .thought ? "Is anything in my worktrees going to conflict with PR #78112?" : planned.input,
                output: planned.output,
                status: .completed, startedAt: start.addingTimeInterval(offset), duration: duration
            )
        }
        return LabTurnTrace(
            id: UUID(), startedAt: start, completedAt: start.addingTimeInterval(offset),
            steps: steps, thought: "No overlap between the PR's files and your open edits.",
            plannedToolCount: 3, absorbedCount: 1
        )
    }
}
