import AppKit
import CmuxNextDaemon
import CmuxNextDesign
import Foundation

/// The Chief Settings card's Automations block (issue 25573): the tasks the person asked the
/// Chief to run on a schedule or when an event happens (`chief.automation.list`), each on one line
/// with that it is paused (what starts it and its next run in its tooltip), and Pause or
/// Resume and Delete (`chief.automation.update` through `onAction`). The Chief makes them in
/// chat with its `automation` tool; this block only shows and changes them.
@MainActor
final class HomeChiefAutomationRows: NSStackView {
    /// Pauses, resumes or deletes automation `id`; the card sends it to the brain.
    var onAction: (_ id: String, _ action: ChiefAutomationAction) -> Void = { _, _ in }
    /// The automations shown, oldest first.
    private(set) var shown: [ChiefAutomation] = []
    /// What each row's buttons do, by button.
    private var actions: [ObjectIdentifier: (id: String, action: ChiefAutomationAction)] = [:]
    private let width: CGFloat

    init(width: CGFloat) {
        self.width = width
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = Metrics.space3
        setAccessibilityIdentifier("cmux.home.chief.automations")
        show([])
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Shows `automations` (the brain's list), or how to make one when there is none.
    func show(_ automations: [ChiefAutomation]) {
        shown = automations
        actions = [:]
        // visible-only: the list holds at most AUTOMATIONS_MAX (20) automations, so teardown touches a handful of rows.
        for view in arrangedSubviews {
            removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        guard !automations.isEmpty else {
            let empty = HomeChiefSettingsView.footnote(HomeEngineStrings.automationsEmpty)
            empty.preferredMaxLayoutWidth = width
            add(empty)
            return
        }
        for automation in automations { add(row(automation)) }
    }

    /// One automation, one line (cmux issue 74459, no caption under it): its name, "Paused" while it is, then Pause or
    /// Resume and Delete as glyph buttons at the trailing edge. What starts it and when it runs next is the name's
    /// tooltip (``detail(_:locale:timeZone:)``).
    private func row(_ automation: ChiefAutomation) -> NSView {
        let name = ThemedLabel(labelWithString: automation.name)
        name.font = Typography.body
        name.lineBreakMode = .byTruncatingTail
        name.toolTip = [Self.detail(automation), automation.prompt].filter { !$0.isEmpty }.joined(separator: "\n")
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let spacer = NSView()
        spacer.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        var views: [NSView] = [name, spacer]
        if automation.paused {
            let paused = ThemedLabel(labelWithString: HomeEngineStrings.automationPaused)
            paused.font = Typography.body
            paused.ink = .secondary
            paused.setContentCompressionResistancePriority(.required, for: .horizontal)
            views.append(paused)
        }
        let toggle = button(automation.paused ? HomeEngineStrings.automationResume : HomeEngineStrings.automationPause,
                            symbol: automation.paused ? "play.fill" : "pause.fill", id: automation.id,
                            action: automation.paused ? .resume : .pause)
        let delete = button(HomeEngineStrings.automationDelete, symbol: "trash", id: automation.id, action: .delete)
        delete.ink = .danger
        views += [toggle, delete]
        let line = NSStackView(views: views)
        line.orientation = .horizontal
        line.alignment = .centerY
        line.spacing = Metrics.space2
        line.setAccessibilityElement(true)
        line.setAccessibilityRole(.group)
        line.setAccessibilityLabel(automation.name)
        line.setAccessibilityIdentifier("cmux.home.chief.automation.\(automation.id)")
        line.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.controlHeight).isActive = true
        return line
    }

    private func button(_ title: String, symbol: String, id: String, action: ChiefAutomationAction) -> AutomationButton {
        let button = AutomationButton(title: title, symbol: symbol, target: self, action: #selector(clicked(_:)))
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

/// An automation's Pause, Resume or Delete: its glyph alone, named for VoiceOver and its tooltip, in the theme's ink.
@MainActor
final class AutomationButton: NSButton {
    var ink: ThemeInk = .secondary { didSet { applyTheme() } }

    init(title: String, symbol: String, target: AnyObject, action: Selector) {
        super.init(frame: .zero)
        self.target = target
        self.action = action
        self.title = ""
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        imagePosition = .imageOnly
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 12, weight: .regular)
        setAccessibilityLabel(title)
        toolTip = title
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 22), heightAnchor.constraint(equalToConstant: 22)])
        setContentHuggingPriority(.required, for: .horizontal)
        applyTheme()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    private func applyTheme() {
        performWithTheme {
            contentTintColor = switch ink {
            case .primary: Palette.textPrimary
            case .secondary: Palette.textSecondary
            case .tertiary: Palette.textTertiary
            case .danger: Palette.danger
            }
        }
    }
}
