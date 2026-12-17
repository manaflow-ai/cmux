public import AppKit
public import CmuxNextDesign
public import CmuxNextSettings
import os

/// The launch's explicit choice between Agent-First and Terminal-First (`app.terminalFirst`), asked once per install:
/// on the first launch and on the first launch after an update that brought it. cmux 2.0 feedback: people were put in
/// Agent-First and never learned that Make cmux Yours could switch them, so Chief felt forced on. One cmux dialog in
/// the front window, two equal answers; Settings > General > Work Style changes it later with one click.
///
/// It never asks when the person already set `app.terminalFirst` (Make cmux Yours, Settings, cmux.json), when
/// onboarding is skipped (captures, tests, `--skip-onboarding`), or after an answer. A dismissal (the window closed,
/// the app quit) is no answer: the next launch asks again.
@MainActor
public enum WorkStyleAsk {
    /// The dialog's accessibility identifier and button ids (automation, tests).
    public static let identifier = "cmux.dialog.workStyle"
    public static let agentFirstButton = "agentFirst"
    public static let terminalFirstButton = "terminalFirst"

    /// Whether this launch asks: onboarding runs (`launchAsks`), this install has no answer yet (``TerminalFirstSetting/askedKey``),
    /// and `app.terminalFirst` is not in the settings file (a person's own value is their answer already).
    /// A `terminal` New Tab template is a terminal-first pick already made (the work-style pick before this setting): no ask.
    public static func shouldAsk(_ snapshot: CmuxConfigSnapshot?, launchAsks: Bool, defaults: UserDefaults) -> Bool {
        guard launchAsks, let snapshot, !defaults.bool(forKey: TerminalFirstSetting.askedKey) else { return false }
        return snapshot.root.value(at: TerminalFirstSetting.configPath) == nil && snapshot.newTabTemplate != .terminal
    }

    /// The dialog: Agent-First (Return keeps today's way) and Terminal-First, each with one line of what it does.
    public static var spec: CmuxDialogSpec {
        CmuxDialogSpec(usesTransientMaterial: true, title: Strings.title, lines: [Strings.agentFirstLine, Strings.terminalFirstLine],
                       buttons: [CmuxDialogButton(id: agentFirstButton, title: Strings.agentFirst, role: .default),
                                 CmuxDialogButton(id: terminalFirstButton, title: Strings.terminalFirst)],
                       leadsWithIcon: true, info: Strings.later, identifier: identifier)
    }

    /// Asks in `window` (the app when nil) when ``shouldAsk(_:launchAsks:defaults:)`` says so, saves the answer as the
    /// person's own `app.terminalFirst` write and records that this install answered. Returns the answer; nil when
    /// it did not ask or nobody answered. `present` stands in for the cmux dialog (tests); nil shows it.
    @discardableResult
    public static func askOnce(settings: SettingsController?, launchAsks: Bool, in window: NSWindow?, defaults: UserDefaults = .standard,
                               present: ((CmuxDialogSpec, CmuxDialogScope) async -> CmuxDialogAnswer)? = nil) async -> WorkStyle? {
        guard let settings, shouldAsk(settings.snapshot, launchAsks: launchAsks, defaults: defaults) else { return nil }
        let scope = window.map(CmuxDialogScope.window) ?? .app
        let answer = if let present { await present(spec, scope) } else { await CmuxDialogCenter.shared.present(spec, in: scope) }
        guard !answer.isDismissal, let style = style(answer.button) else { return nil }
        // Answered, also when the write below fails: the person chose, and Settings says what is set.
        defaults.set(true, forKey: TerminalFirstSetting.askedKey)
        do {
            // The answer is written either way (an explicit false too), so a cmux.json synced to another Mac does not ask again.
            try await settings.setSettings([(TerminalFirstSetting.configPath, .bool(style == .terminal))], by: .user)
        } catch {
            Logger(subsystem: "com.cmuxterm.app.next", category: "onboarding")
                .error("work style not saved: \(String(describing: error), privacy: .public)")
        }
        return style
    }

    /// The way to work a button id names.
    static func style(_ button: String) -> WorkStyle? {
        switch button {
        case agentFirstButton: .gui
        case terminalFirstButton: .terminal
        default: nil
        }
    }

    /// Table WorkStyle.
    enum Strings {
        private static func t(_ key: StaticString, _ value: String.LocalizationValue) -> String {
            String(localized: key, defaultValue: value, table: "WorkStyle", bundle: .localizedModule)
        }

        static var title: String { t("workStyle.ask.title", "How do you want to work in cmux?") }
        static var agentFirst: String { t("workStyle.ask.agentFirst", "Agent-First") }
        static var terminalFirst: String { t("workStyle.ask.terminalFirst", "Terminal-First") }
        static var agentFirstLine: String { t("workStyle.ask.agentFirst.line", "Agent-First: Chief and agent chats; a new tab starts a chat.") }
        static var terminalFirstLine: String {
            t("workStyle.ask.terminalFirst.line", "Terminal-First: Chief stays off; new workspaces, windows and tabs open a terminal.")
        }
        static var later: String { t("workStyle.ask.later", "Change it any time in Settings > General > Work Style.") }
    }
}
