import AppKit
import CmuxNextDaemon
import CmuxNextDesign
import Foundation

/// The Chief Settings card's Automations block (issue 25573): the tasks the person asked the
/// Chief to run on a schedule or when an event happens (`chief.automation.list`), each with what
/// starts it, its next run or that it is paused, and Pause or
/// Resume and Delete (`chief.automation.update` through `onAction`). The Chief makes them in
/// chat with its `automation` tool; this block only shows and changes them.
@MainActor
final class HomeChiefAutomationRows: NSStackView {
    /// Pauses, resumes or deletes automation `id`; the card sends it to the brain.
    var onAction: (_ id: String, _ action: ChiefAutomationAction) -> Void = { _, _ in }
    /// The automations shown, oldest first.
    private(set) var shown: [ChiefAutomation] = []
    private struct AppliedKey: Equatable {
        let automations: [ChiefAutomation]
        let userScale: CGFloat
        let localeID: String
        let timeZoneID: String
    }

    /// What each row's buttons do, by button.
    private var actions: [ObjectIdentifier: (id: String, action: ChiefAutomationAction)] = [:]
    private let width: CGFloat
    private var appliedKey: AppliedKey?
    var onRebuild: (@MainActor () -> Void)?

    init(width: CGFloat) {
        self.width = width
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 2
        setAccessibilityIdentifier("cmux.home.chief.automations")
        show([])
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows `automations` (the brain's list), or how to make one when there is none.
    func show(_ automations: [ChiefAutomation]) {
        let key = AppliedKey(automations: automations, userScale: Typography.userScale,
                             localeID: Locale.current.identifier, timeZoneID: TimeZone.current.identifier)
        if appliedKey == key, arrangedSubviews.count == max(automations.count, 1) { return }
        appliedKey = key
        shown = automations
        actions = [:]
        // visible-only: the list holds at most AUTOMATIONS_MAX (20) automations, so teardown touches a handful of rows.
        for view in arrangedSubviews {
            removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        onRebuild?()
        guard !automations.isEmpty else {
            let empty = HomeChiefSettingsView.footnote(HomeEngineStrings.automationsEmpty)
            empty.preferredMaxLayoutWidth = width
            add(empty)
            return
        }
        let bodyFont = Typography.body
        let captionFont = Typography.system(size: TypeScale.caption, weight: TypeScale.regular)
        for automation in automations { add(row(automation, bodyFont: bodyFont, captionFont: captionFont)) }
    }

    /// One compact V3 horizontal automation row: name + schedule/status on the left, quiet actions on the right.
    private func row(_ automation: ChiefAutomation, bodyFont: NSFont, captionFont: NSFont) -> NSView {
        let name = ThemedLabel(labelWithString: automation.name)
        name.font = bodyFont
        name.ink = .primary
        name.lineBreakMode = .byTruncatingTail
        name.toolTip = automation.prompt
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let detailText = Self.detail(automation)
        let detail = ThemedLabel(labelWithString: detailText)
        detail.font = captionFont
        detail.ink = .secondary
        detail.lineBreakMode = .byTruncatingTail
        detail.toolTip = detailText
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let info = NSStackView(views: [name, detail])
        info.orientation = .vertical
        info.alignment = .leading
        info.spacing = 1
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let toggle = button(automation.paused ? HomeEngineStrings.automationResume : HomeEngineStrings.automationPause,
                            id: automation.id, action: automation.paused ? .resume : .pause, destructive: false)
        let delete = button(HomeEngineStrings.automationDelete, id: automation.id, action: .delete, destructive: true)
        let buttons = NSStackView(views: [toggle, delete])
        buttons.orientation = .horizontal
        buttons.spacing = 2
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        let row = HomeChiefQuietRowView(leading: info, trailing: buttons, minHeight: 38)
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.group)
        row.setAccessibilityLabel(automation.name)
        row.setAccessibilityIdentifier("cmux.home.chief.automation.\(automation.id)")
        return row
    }

    private func button(_ title: String, id: String, action: ChiefAutomationAction, destructive: Bool) -> HomeChiefQuietActionButton {
        let button = HomeChiefQuietActionButton(title: title, destructive: destructive, target: self, action: #selector(clicked(_:)))
        button.setAccessibilityIdentifier("cmux.home.chief.automation.\(id).\(action.rawValue)")
        actions[ObjectIdentifier(button)] = (id, action)
        return button
    }

    @objc private func clicked(_ sender: NSButton) {
        guard let (id, action) = actions[ObjectIdentifier(sender)] else { return }
        onAction(id, action)
    }

    private func add(_ view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: widthAnchor).isActive = true
    }

    /// What starts `automation`, then that it is paused or when it runs next: "Schedule: 0 9 * * * ·
    /// Next: Oct 27, 2026 at 9:00 AM".
    nonisolated static func detail(_ automation: ChiefAutomation, locale: Locale = .current,
                                   timeZone: TimeZone = .current) -> String {
        var parts = [trigger(automation.trigger)]
        if automation.paused {
            parts.append(HomeEngineStrings.automationPaused)
        } else if let next = automation.nextMs {
            var style = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale)
            style.timeZone = timeZone
            parts.append(String(format: HomeEngineStrings.automationNextFormat,
                                Date(timeIntervalSince1970: next / 1000).formatted(style)))
        }
        return parts.joined(separator: " · ")
    }

    /// What starts an automation, as the person reads it.
    nonisolated static func trigger(_ trigger: ChiefAutomation.Trigger) -> String {
        switch trigger {
        case .schedule(let cron): String(format: HomeEngineStrings.automationScheduleFormat, cron)
        case .agentDone(nil): HomeEngineStrings.automationAgentDone
        case .agentDone(let matches?): String(format: HomeEngineStrings.automationAgentDoneMatchingFormat, matches)
        case .other(let type): type
        }
    }
}
