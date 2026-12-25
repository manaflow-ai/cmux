import AppKit
import CmuxNextDesign

extension SidebarPriorityRowView {
    private static let elapsedFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.minute, .hour, .day]
        return formatter
    }()

    static func placeText(machine: String?, project: String?) -> String {
        switch (machine, project) {
        case let (machine?, project?): "\(machine) · \(project)"
        case let (machine?, nil): machine
        case let (nil, project?): project
        case (nil, nil): ""
        }
    }

    static func chipText(_ state: SidebarPriorityEntry.State, now: Date) -> String {
        switch state {
        case .needsYou: Strings.priorityNeedsYou
        case .done: Strings.priorityDone
        case .failed: Strings.priorityFailed
        case .lost: Strings.priorityLost
        case .ciFailing: Strings.priorityCIFailing
        case .working(let since):
            since.flatMap { elapsed(from: $0, to: now) }.map(Strings.priorityWorking(for:)) ?? Strings.priorityWorking
        case .idle: Strings.priorityIdle
        }
    }

    /// Visible status text is limited to a working duration; the indicator carries the routine
    /// state, so every row does not repeat a status word beside its harness icon.
    static func visibleChipText(_ state: SidebarPriorityEntry.State, now: Date) -> String {
        guard case .working(let since) = state else { return "" }
        return since.flatMap { elapsed(from: $0, to: now) } ?? ""
    }

    /// With status words (`sidebar.priorityView.statusWords`) every row but an idle one says its state
    /// ("Needs you", "Done", "Working 5m"); without, only a working row's time shows.
    static func visibleChipText(_ state: SidebarPriorityEntry.State, now: Date, statusWords: Bool) -> String {
        guard statusWords else { return visibleChipText(state, now: now) }
        return state == .idle ? "" : chipText(state, now: now)
    }

    /// "5m", "2h": the largest whole unit, nil under a minute.
    static func elapsed(from start: Date, to now: Date) -> String? {
        let seconds = now.timeIntervalSince(start)
        guard seconds >= 60 else { return nil }
        return elapsedFormatter.string(from: seconds)
    }

    /// Attention for needs you, danger for failed, lost or Red CI, dim otherwise; workspace rows use it too.
    static func chipColor(_ state: SidebarPriorityEntry.State) -> NSColor {
        switch state {
        case .needsYou: Palette.attention
        case .failed, .lost, .ciFailing: Palette.danger
        case .done, .working, .idle: Palette.textTertiary
        }
    }

    static func indicatorState(_ state: SidebarPriorityEntry.State) -> StatusIndicatorState {
        switch state {
        case .needsYou: .waiting
        case .working: .working
        case .failed, .lost, .ciFailing: .error
        case .done, .idle: .idle
        }
    }
}
