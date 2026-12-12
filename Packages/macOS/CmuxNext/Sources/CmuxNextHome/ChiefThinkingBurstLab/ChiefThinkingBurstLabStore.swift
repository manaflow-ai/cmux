import AppKit
import Foundation
import Observation
import SwiftUI

/// The lab's one state machine. Every pane reads this store, so one send, one tool step and one
/// reply change all five directions in the same frame.
///
/// The burst modes follow `optchat-chief/src/brain/steer.rs`: a message sent during a turn is read
/// at the next tool boundary and never cuts a running call.
@Observable
final class ChiefThinkingBurstLabStore {
    // The trigger the inspector opened from moves with the layout: the inspector closes.
    var layoutMode: LabLayoutMode = .sideBySide {
        didSet { if oldValue != layoutMode { onCloseInspector?() } }
    }
    /// The direction Single shows.
    var direction: LabDirection = .headerIsland {
        didSet { if oldValue != direction { onCloseInspector?() } }
    }
    var burstMode: LabBurstMode = .instantStartMidTurnSteer
    var appearanceMode: LabAppearanceMode = .system {
        didSet { onAppearanceChange?(appearanceMode) }
    }

    var messages: [LabMessage] = []
    var activeTrace: LabTurnTrace?
    var composerText: String = ""
    /// The display clock: ticks only while a turn runs.
    var now: Date = Date()
    /// Grows with the transcript, so every pane scrolls to its end together.
    var scrollVersion: Int = 0

    /// Coalesce: when the held burst starts its turn; nil when nothing is held.
    var holdDeadline: Date?
    var foldFlash: LabFoldFlash?

    var inspectedTraceID: UUID?
    var focusedStepID: UUID?
    var inspectorIsDrawer: Bool = false
    /// Counts inspector opens: each open starts from its own default of open and closed steps.
    var inspectVersion: Int = 0

    @ObservationIgnored var onAppearanceChange: ((LabAppearanceMode) -> Void)?
    @ObservationIgnored var onOpenInspector: ((LabInspectorRequest) -> Void)?
    @ObservationIgnored var onCloseInspector: (() -> Void)?

    @ObservationIgnored var clock: Timer?
    @ObservationIgnored var holdTask: Task<Void, Never>?
    @ObservationIgnored var turnTask: Task<Void, Never>?
    @ObservationIgnored var demoTask: Task<Void, Never>?
    @ObservationIgnored var flashTask: Task<Void, Never>?
    @ObservationIgnored var heldMessageIDs: [UUID] = []
    @ObservationIgnored var pendingFollowUps: [(id: UUID, text: String)] = []
    @ObservationIgnored var turnTexts: [String] = []
    @ObservationIgnored var turnSequence: Int = 0
    @ObservationIgnored var burstGroupID: UUID?
    @ObservationIgnored var lastSendAt: Date?

    /// How long Coalesce waits for the next message.
    static let holdWindow: TimeInterval = 0.8

    init() {
        seedConversation()
    }

    var isHolding: Bool { holdDeadline != nil }

    var clusters: [LabCluster] { LabCluster.group(messages) }

    func tearDown() {
        cancelWork()
        onCloseInspector?()
    }

    func reset() {
        cancelWork()
        inspectedTraceID = nil
        focusedStepID = nil
        onCloseInspector?()
        animate {
            seedConversation()
            scrollVersion &+= 1
        }
    }

    func cancelWork() {
        turnSequence += 1
        turnTask?.cancel()
        turnTask = nil
        holdTask?.cancel()
        holdTask = nil
        demoTask?.cancel()
        demoTask = nil
        flashTask?.cancel()
        flashTask = nil
        clock?.invalidate()
        clock = nil
        // A message the cancelled run still held or queued gets no turn: it reads as delivered,
        // never as waiting for a turn that is gone.
        for index in messages.indices where messages[index].delivery == .holding || messages[index].delivery == .queued {
            messages[index].delivery = .delivered
        }
        heldMessageIDs.removeAll()
        pendingFollowUps.removeAll()
        turnTexts.removeAll()
        burstGroupID = nil
        lastSendAt = nil
        activeTrace = nil
        holdDeadline = nil
        foldFlash = nil
    }

    /// Every change the panes animate goes through here: one spring, off under Reduce Motion.
    func animate(_ animation: Animation = LabMotion.snap, _ change: () -> Void) {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            change()
        } else {
            withAnimation(animation, change)
        }
    }

    // MARK: - Inspector

    func trace(for id: UUID) -> LabTurnTrace? {
        if let activeTrace, activeTrace.id == id { return activeTrace }
        return messages.first(where: { $0.completedTrace?.id == id })?.completedTrace
    }

    var inspectedTrace: LabTurnTrace? {
        if let inspectedTraceID, let found = trace(for: inspectedTraceID) { return found }
        return activeTrace ?? messages.last(where: { $0.completedTrace != nil })?.completedTrace
    }

    var latestTraceID: UUID? {
        activeTrace?.id ?? messages.last(where: { $0.completedTrace != nil })?.completedTrace?.id
    }

    func inspect(_ traceID: UUID, step stepID: UUID? = nil, anchor: CGRect? = nil, drawer: Bool = false) {
        inspectedTraceID = traceID
        focusedStepID = stepID
        inspectorIsDrawer = drawer
        inspectVersion &+= 1
        onOpenInspector?(LabInspectorRequest(traceID: traceID, stepID: stepID, anchor: anchor, isDrawer: drawer))
    }

    // MARK: - Layout

    func zoom(into direction: LabDirection) {
        self.direction = direction
        layoutMode = .single
    }

    func stepDirection(_ offset: Int) {
        let all = LabDirection.allCases
        guard let index = all.firstIndex(of: direction) else { return }
        direction = all[(index + offset + all.count) % all.count]
    }

    // MARK: - Composer

    func composerTextDidChange(_ text: String) {
        composerText = text
        // Typing-aware: each keystroke during the hold gives the person the full window again.
        if isHolding, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            armHold()
        }
    }

    @discardableResult
    func sendDraft() -> Bool {
        let trimmed = composerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // Enter on spaces only: the field is cleared, so the draft is too.
            composerText = ""
            return false
        }
        // The field clears before any turn logic runs: Enter never waits for Chief.
        composerText = ""
        send(trimmed)
        return true
    }

    func send(_ text: String) {
        let sentAt = Date()
        now = sentAt
        let sameBurst = lastSendAt.map { sentAt.timeIntervalSince($0) < 45 } ?? false
        let group = (sameBurst ? burstGroupID : nil) ?? UUID()
        burstGroupID = group
        lastSendAt = sentAt

        let running = activeTrace != nil && !isHolding
        // A burst that is already held stays held, also when the mode changed under it.
        let holds = !running && (burstMode == .typingAwareCoalesce || isHolding)
        let delivery: LabDeliveryState
        if running {
            delivery = .queued
        } else if holds {
            delivery = .holding
        } else {
            delivery = .delivered
        }
        let message = LabMessage(role: .user, text: text, timestamp: sentAt, burstGroupID: group, delivery: delivery)
        // The bubble is in the transcript before the turn decides anything.
        animate {
            messages.append(message)
            scrollVersion &+= 1
        }

        if running {
            pendingFollowUps.append((id: message.id, text: text))
            turnTexts.append(text)
        } else if holds {
            hold(message, sentAt: sentAt)
        } else {
            turnTexts = [text]
            startTurn(sentAt: sentAt)
        }
    }

    // MARK: - One-click runs

    func runMultiToolTurn() {
        cancelWork()
        send("Check PR #78112, list my workspaces, and start Codex on the failing test.")
    }

    func runFourMessageBurst() {
        cancelWork()
        let burst = [
            "hey check PR #78112",
            "also see which workspaces are dirty",
            "don’t touch chief-picker-opus",
            "ping me once Codex starts",
        ]
        demoTask = Task { @MainActor [weak self] in
            for (index, text) in burst.enumerated() {
                guard !Task.isCancelled, let self else { return }
                self.send(text)
                if index < burst.count - 1 {
                    try? await Task.sleep(for: .milliseconds(320))
                }
            }
        }
    }

    // MARK: - Display clock

    func startClock() {
        guard clock == nil else { return }
        // A display clock for the elapsed tenths, not a synchronisation delay.
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] timer in
            guard self != nil else { return timer.invalidate() }
            Task { @MainActor [weak self] in self?.now = Date() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clock = timer
    }

    func stopClockIfIdle() {
        guard activeTrace == nil else { return }
        clock?.invalidate()
        clock = nil
    }
}
