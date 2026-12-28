import AppKit
import CmuxNextDesign

/// The steps of a Set Up cmux or Start cmux run (``MacScreenDeviceRun``), under a Mac's row on the
/// Screen Sharing page and in the offline card: a heading that says where the run stands, then one
/// line per step the CLI reported, in the Add Machine checklist's glyph language (done, warning,
/// failed, skipped). The app says what a step means; the daemon's own line and fix, which the CLI
/// prints, are behind Details when a step warned or failed.
@MainActor
enum MacScreenSetupChecklist {
    static var startShort: String { L.t("macScreen.setup.startShort", "Start cmux") }

    static func startTitle(_ name: String) -> String {
        String(format: L.t("macScreen.setup.start", "Start cmux on %@"), name)
    }

    /// The heading of a run: running, done, failed, or this cmux too old for the verb.
    static func heading(_ run: MacScreenDeviceRun, name: String) -> String {
        let start = run.verb == .start
        switch run.phase {
        case .running:
            return String(format: start ? L.t("macScreen.setup.starting", "Starting cmux on %@…")
                : L.t("macScreen.setup.settingUp", "Setting up cmux on %@…"), name)
        case .succeeded:
            return String(format: start ? L.t("macScreen.setup.started", "cmux is running on %@.")
                : L.t("macScreen.setup.setUpDone", "cmux is set up on %@."), name)
        case .failed:
            return String(format: start ? L.t("macScreen.setup.startFailed", "Couldn’t start cmux on %@.")
                : L.t("macScreen.setup.setUpFailed", "Couldn’t set up cmux on %@."), name)
        case .needsNewerCmux:
            return L.t("macScreen.setup.needsNewer", "This version of cmux can’t do this yet. Update cmux on this Mac, then try again.")
        }
    }

    /// A step's glyph and ink, as the Add Machine checklist tells them apart.
    static func glyph(_ state: MacScreenDeviceStep.State) -> (symbol: String, ink: KeyPath<MacScreenColors, NSColor>) {
        switch state {
        case .ok, .changed: ("checkmark.circle.fill", \.success)
        case .warn: ("exclamationmark.triangle.fill", \.attention)
        case .fail: ("xmark.octagon.fill", \.danger)
        case .skip: ("minus.circle", \.tertiary)
        }
    }

    /// The checklist; `done` hides a finished run (its Done button).
    static func make(_ run: MacScreenDeviceRun, name: String, id: String, details: @escaping () -> Void, done: @escaping () -> Void) -> NSView {
        let column = MacScreenStack.make(.vertical, spacing: 6, alignment: .leading)
        column.setAccessibilityElement(true)
        column.setAccessibilityRole(.group)
        column.setAccessibilityIdentifier(id)
        column.setAccessibilityLabel(heading(run, name: name))
        var head: [NSView] = []
        switch run.phase {
        case .running:
            let spinner = StatusIndicatorView.spinner()
            spinner.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                spinner.widthAnchor.constraint(equalToConstant: 14),
                spinner.heightAnchor.constraint(equalToConstant: 14),
            ])
            spinner.spin(true)
            head.append(spinner)
        case .succeeded:
            head.append(MacScreenGlyph("checkmark.circle.fill", font: MacScreenType.body, ink: \.success))
        case .failed:
            head.append(MacScreenGlyph("xmark.octagon.fill", font: MacScreenType.body, ink: \.danger))
        case .needsNewerCmux:
            head.append(MacScreenGlyph("exclamationmark.triangle.fill", font: MacScreenType.body, ink: \.attention))
        }
        let title = MacScreenText(heading(run, name: name), font: MacScreenType.emphasized, wraps: true)
        head.append(title)
        if !run.isRunning {
            head.append(MacScreenSpacer())
            head.append(MacScreenButton(L.t("macScreen.setup.done", "Done"), compact: true, id: "\(id).done", action: done))
        }
        let heading = MacScreenStack.make(.horizontal, spacing: 6, alignment: .centerY, head)
        MacScreenStack.addFullWidth(heading, to: column)
        if case let .failed(message) = run.phase, !message.isEmpty {
            MacScreenStack.addFullWidth(MacScreenText(message, font: MacScreenType.caption, ink: \.secondary, wraps: true), to: column)
        }
        for step in run.steps {
            if let words = words(step, name: name) { MacScreenStack.addFullWidth(stepLine(words, state: step.state), to: column) }
        }
        let own = run.steps.filter { $0.state == .warn || $0.state == .fail }.map(ownLine)
        if !own.isEmpty {
            let toggle = MacScreenButton(L.t("macScreen.setup.details", "Details"), compact: true, id: "\(id).details", action: details)
            toggle.setAccessibilityExpanded(run.showsDetails)
            column.addArrangedSubview(toggle)
            if run.showsDetails {
                MacScreenStack.addFullWidth(MacScreenText(own.joined(separator: "\n"), font: MacScreenType.caption, ink: \.secondary, wraps: true), to: column)
            }
        }
        return column
    }

    /// What a step means to a person; nil when it has nothing to say (a step that was not needed, or one that says the
    /// same as the line before). A step this build does not know says its own line.
    static func words(_ step: MacScreenDeviceStep, name: String) -> String? {
        let good = step.state == .ok || step.state == .changed
        if step.step == "reach" {
            if good { return String(format: L.t("macScreen.setup.step.connected", "Connected to %@"), name) }
            return String(format: step.state == .skip ? L.t("macScreen.setup.step.unsupported", "cmux doesn’t run on %@")
                : L.t("macScreen.setup.step.cantConnect", "Can’t connect to %@. Check that Remote Login is on, or add the device again."), name)
        }
        if step.state == .skip { return nil }
        switch step.step {
        case "app":
            return good ? L.t("macScreen.setup.step.appReady", "cmux is up to date") : L.t("macScreen.setup.step.appFailed", "Couldn’t update cmux")
        case "login-item" where good:
            return nil
        case "daemon", "login-item":
            return good ? L.t("macScreen.setup.step.backgroundReady", "cmux runs in the background")
                : L.t("macScreen.setup.step.backgroundFailed", "cmux can’t run in the background")
        case "start":
            if good { return L.t("macScreen.setup.step.opened", "cmux is open") }
            return step.state == .warn ? L.t("macScreen.setup.step.notOpenYet", "cmux isn’t open yet") : L.t("macScreen.setup.step.openFailed", "Couldn’t open cmux")
        case "sign-in":
            return good ? L.t("macScreen.setup.step.signedIn", "Signed in") : L.t("macScreen.setup.step.notSignedIn", "Not signed in")
        case "share":
            return good ? L.t("macScreen.setup.step.shareReady", "Screen Sharing is ready") : L.t("macScreen.setup.step.shareNotReady", "Screen Sharing isn’t ready")
        default:
            return ownLine(step)
        }
    }

    /// The daemon's own line, as the CLI prints it.
    private static func ownLine(_ step: MacScreenDeviceStep) -> String {
        [step.detail.isEmpty ? step.step : "\(step.step) · \(step.detail)", step.fix ?? ""].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func stepLine(_ words: String, state: MacScreenDeviceStep.State) -> NSView {
        let (symbol, ink) = glyph(state)
        let mark = MacScreenGlyph(symbol, font: MacScreenType.caption, ink: ink, width: 14)
        let text = MacScreenText(words, font: MacScreenType.caption, ink: state == .skip ? \.tertiary : \.primary, wraps: true)
        let row = MacScreenStack.make(.horizontal, spacing: 6, alignment: .top, [mark, text])
        row.setAccessibilityElement(true)
        row.setAccessibilityRole(.staticText)
        row.setAccessibilityLabel(words)
        return row
    }
}
