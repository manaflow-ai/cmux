import CmuxHomeCore
import Foundation

/// The Chief's "working on" line (`run.activity`, HomeStore.live) in
/// MessagesLab's host status-line slot (ask 9, `.setNotice`): the line and
/// the time since that work began, which the app counts itself (the owner
/// sends no per-second frames). The clock runs only while a line shows.
@MainActor
final class HomeLiveLine {
    /// Sends the line (nil: none) to the transcript's store.
    var dispatch: (String?) -> Void = { _ in }
    private var activity: HomeLiveActivity?
    /// The run's newest thought (``HomeLiveRun/thought``): the narration row's source.
    private var thought: String?
    private var shown: String?
    /// How the line reads (Debug Settings > Home > Running indicator), read at each tick so a
    /// change shows on the next second.
    var style: () -> HomeTurnProgressStyle = { .narrated }
    private var clock: Timer?
    private var hiding = false
    /// Counts hide requests: a close pending for an earlier one never closes a later one early.
    private var hides = 0
    private let now: () -> Date
    private nonisolated(unsafe) var preferenceObserver: NSObjectProtocol?
    /// Preserved steps from the most recently completed turn so completed receipts stay inspectable.
    private(set) var lastCompletedSteps: HomeTurnSteps?

    init(now: @escaping () -> Date = Date.init) {
        self.now = now
        preferenceObserver = NotificationCenter.default.addObserver(
            forName: HomeThinkingPresentationPreferences.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.tick() }
        }
    }

    deinit {
        if let preferenceObserver {
            NotificationCenter.default.removeObserver(preferenceObserver)
        }
    }

    func show(_ activity: HomeLiveActivity?, thought: String? = nil) {
        if activity != nil {
            hiding = false
            lastCompletedSteps = nil
        }
        if let activity {
            steps.record(activity)
            steps.recordThought(thought, at: now())
        }
        if thought != self.thought {
            self.thought = thought
            // A new thought on the same step: the narration row changes now, not on the next second.
            if activity != nil, activity == self.activity, clock != nil { tick() }
        }
        // The same line again after a hide stopped its clock: the clock runs again.
        guard activity != self.activity || (activity != nil && clock == nil) else { return }
        self.activity = activity
        clock?.invalidate()
        clock = nil
        if activity != nil {
            // A display clock for the elapsed seconds, not a synchronisation delay.
            let clock = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
                guard self != nil else { return timer.invalidate() } // the line's view went away
                Task { @MainActor [weak self] in self?.tick() }
            }
            RunLoop.main.add(clock, forMode: .common)
            self.clock = clock
        }
        tick()
    }

    /// The line closes on the display frame after the one that presents the commit that lands the reply
    /// (cx-06vn1: the first display link fire after that commit starts the frame that presents it, so a
    /// change there joins the hand-off frame); a line shown again before then stays.
    func hide(after controller: ChatController) {
        guard activity != nil, !hiding else { return }
        hiding = true
        hides += 1
        let ticket = hides
        closeAfterHandOffFires = nil
        // A pending close shows the line as it is: no new second while it waits.
        clock?.invalidate()
        clock = nil
        // Not on screen (occluded, minimized, no window): no display frame comes and nothing moves on screen.
        guard controller.host.window?.occlusionState.contains(.visible) == true else { return close(ticket, controller) }
        controller.nextFrame { [weak self, weak controller] in
            guard let self, self.hiding, self.hides == ticket else { return }
            guard let controller else { return self.close(ticket, nil) }
            controller.nextFrame { [weak self, weak controller] in self?.close(ticket, controller) }
        }
    }

    private func close(_ ticket: Int, _ controller: ChatController?) {
        guard hiding, hides == ticket else { return }
        hiding = false
        let finishedAt = now()
        let prefs = HomeThinkingPresentationPreferences.shared
        if let overrideStyle = prefs.liveTranscriptStyleOverride, prefs.preserveCompletedSteps, !steps.steps.isEmpty {
            var completed = steps
            completed.markCompleted(at: finishedAt)
            lastCompletedSteps = completed
            self.activity = nil
            self.thought = nil
            clock?.invalidate()
            clock = nil
            steps = HomeTurnSteps()
            let receipt = Self.completedReceiptText(for: completed, style: overrideStyle, at: finishedAt)
            shown = receipt
            dispatch(receipt)
        } else {
            lastCompletedSteps = nil
            self.activity = nil
            self.thought = nil
            clock?.invalidate()
            clock = nil
            steps = HomeTurnSteps()
            shown = nil
            dispatch(nil)
            onClose?()
        }
        closed(fires: controller?.frameTick.fires)
    }

    /// Automation (DEBUG socket): the display frame the reply's hand-off (`.streamEnd(_, replacedBy:)`) was
    /// dispatched in, and the display frames from it to the line's close (nil: no line closed after a hand-off).
    var handOffFire: Int?
    private(set) var closeAfterHandOffFires: Int?

    private func closed(fires: Int?) {
        closeAfterHandOffFires = if let fires, let handOffFire { fires - handOffFire } else { nil }
        handOffFire = nil
    }

    /// The transcript's store was made again (install): it shows the line again.
    func resend() {
        shown = nil
        tick()
    }

    func stop() {
        // A close pending when the view stops never runs.
        hiding = false
        hides += 1
        clock?.invalidate()
        clock = nil
    }

    private func tick() {
        onTick?()
        let at = now()
        let prefs = HomeThinkingPresentationPreferences.shared
        let text: String?
        if let activity {
            if let overrideStyle = prefs.liveTranscriptStyleOverride {
                text = Self.liveStatusText(steps: steps, current: activity, thought: thought, now: at,
                                           progressStyle: style(),
                                           presentationStyle: overrideStyle)
            } else {
                text = HomeTurnProgress(steps: steps.steps, current: activity, thought: thought, now: at, style: style()).text
            }
        } else if let completed = lastCompletedSteps, let overrideStyle = prefs.liveTranscriptStyleOverride, prefs.preserveCompletedSteps {
            text = Self.completedReceiptText(for: completed, style: overrideStyle, at: at)
        } else {
            text = nil
        }
        guard text != shown else { return }
        shown = text
        dispatch(text)
    }

    /// The running turn's steps so far (one per distinct "working on" line), for the details popover.
    private(set) var steps = HomeTurnSteps()
    /// Each display-clock second (and each new line): an open details popover counts on.
    var onTick: (() -> Void)?
    /// The turn's line closed: an open details popover closes with it.
    var onClose: (() -> Void)?

    /// The current details (steps, thoughts, durations, total) — live while running, or preserved after completion.
    func details() -> HomeTurnDetails? {
        if activity != nil {
            return steps.details(now: now())
        }
        return lastCompletedSteps?.details(now: now())
    }

    static func liveStatusText(steps: HomeTurnSteps, current activity: HomeLiveActivity, thought: String?, now: Date,
                               progressStyle: HomeTurnProgressStyle,
                               presentationStyle: HomeThinkingPresentationStyle) -> String {
        let base = HomeTurnProgress(steps: steps.steps, current: activity, thought: thought, now: now, style: progressStyle)
        let elapsedText = elapsed(now.timeIntervalSince(activity.since))
        let toolCount = steps.toolStepCount
        let stepCount = max(1, steps.steps.count)
        let activeLine = activity.line
        switch presentationStyle {
        case .liveCaption:
            // "Checking 4 workspaces · 2.4s ⌄": one caption, no chrome.
            let timePart = elapsedText.map { " · \($0)" } ?? ""
            return "\(activeLine)\(timePart) ⌄"
        case .glassOrb:
            // The orb's ticker: the step, its number, the time.
            let timePart = elapsedText.map { " · \($0)" } ?? ""
            return "\(activeLine) · \(stepCount)\(timePart)"
        case .marginRail:
            return base.text
        case .bubbleShelf:
            // The shelf's running list of step names.
            let names = steps.steps.suffix(3).map(\.line).joined(separator: " · ")
            let timePart = elapsedText.map { " · \($0)" } ?? ""
            return "\(names.isEmpty ? activeLine : names)\(timePart)"
        case .composerDock:
            if let narration = base.narration ?? (activity.line == "Thinking" ? nil : thought.flatMap(HomeTurnProgress.withoutMessageIDs)) {
                let toolsPart = toolCount > 0 ? " · \(toolCount) \(toolCount == 1 ? "call" : "calls")" : ""
                return "\(narration)\(toolsPart)"
            }
            return base.text
        }
    }

    static func completedReceiptText(for completed: HomeTurnSteps, style: HomeThinkingPresentationStyle, at now: Date) -> String {
        let info = completed.details(now: now)
        let duration = HomeTurnStatusView.duration(info.total)
        let tools = completed.toolStepCount
        let countLabel = tools > 0
            ? "\(tools) \(tools == 1 ? "tool" : "tools")"
            : "\(completed.steps.count) \(completed.steps.count == 1 ? "step" : "steps")"
        switch style {
        case .liveCaption:
            return "\(countLabel) · \(duration) ⌄"
        case .glassOrb:
            return "\(completed.steps.count) \(completed.steps.count == 1 ? "step" : "steps") · \(duration) ⌄"
        case .marginRail:
            return "\(completed.steps.count) \(completed.steps.count == 1 ? "step" : "steps") · \(duration)"
        case .bubbleShelf:
            return "\(countLabel) · \(duration) ⌄"
        case .composerDock:
            return "Inspect \(tools) \(tools == 1 ? "call" : "calls") · \(duration)"
        }
    }

    private static let minutes = formatter([.minute, .second])
    private static let hours = formatter([.hour, .minute])

    private static func formatter(_ units: NSCalendar.Unit) -> DateComponentsFormatter {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.allowedUnits = units
        formatter.maximumUnitCount = 2
        return formatter
    }

    static func text(_ activity: HomeLiveActivity, now: Date) -> String {
        guard let elapsed = elapsed(now.timeIntervalSince(activity.since)) else { return activity.line }
        return "\(activity.line) · \(elapsed)"
    }

    /// "4s", "1m 5s", "2h 3m"; nil under a second.
    static func elapsed(_ interval: TimeInterval) -> String? {
        let seconds = interval.rounded(.down)
        guard seconds.isFinite, seconds >= 1 else { return nil }
        let formatter = seconds >= 3600 ? hours : minutes
        return formatter.string(from: seconds)
    }
}

extension MessagesLabHomeView {
    /// Automation (DEBUG socket): the host status line under the transcript (ask 9, `.setNotice`).
    public var debugStatusLine: String? { controller.store?.state.ui.notice }
    /// Automation (DEBUG socket): whole-window rebuilds of the projection (no animation, a scroll restore).
    public var debugRebuilds: Int { projection.rebuilds }
    /// Automation (DEBUG socket): the streaming bubbles' texts (ask 11), oldest first.
    public var debugStreamTexts: [String] { controller.store?.state.ui.streams.filter { !$0.parts.isEmpty }.map(\.text) ?? [] }
    /// Automation (DEBUG socket): display frames from the reply's hand-off to the activity line's close.
    public var debugLineCloseAfterHandOffFires: Int? { projection.liveLine.closeAfterHandOffFires }
}

extension HomeProjection {
    /// Dispatches the running reply's stream actions; the hand-off (`.streamEnd(_, replacedBy: message)`)
    /// notes its display frame for automation (cx-06vn1).
    func dispatchStreamed(_ actions: [Action]) {
        for action in actions {
            if case .streamEnd(_, _?) = action { liveLine.handOffFire = controller.frameTick.fires }
            controller.dispatch(action)
        }
    }
}
