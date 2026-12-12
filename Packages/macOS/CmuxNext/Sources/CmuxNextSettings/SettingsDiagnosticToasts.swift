import AppKit
import CmuxNextActions
import CmuxNextCompat
import CmuxNextDesign

/// Tells the person when cmux-next.json holds a value this build refuses
/// (`SettingsDiagnosticNotices`): a toast on the key window names the key,
/// the value and why. Its button opens the key's Settings row (which says it
/// too), Keyboard Shortcuts for a shortcut, or the file for a key Settings has
/// no row for and for a file that does not parse. A refusal is announced
/// once, also across launches, until it is fixed; a refusal that finds no
/// window waits for the next window that becomes key. Fixing the refusal the
/// toast names closes it. An agent or a hand edit that writes the file past
/// `cmux settings set` no longer fails silently. The app turns it on with
/// `SettingsController.start(announcingDiagnostics: true)`; Debug Settings
/// `settings.diagnosticToast` shows it for 12 seconds or until closed. Off by default (Leo
/// 2026-11-25: "make it stop showing the customization not applied/reviewd and stuff popup
/// tosts"): the refused value is shown inline at its Settings row, not popped.
@MainActor
final class SettingsDiagnosticToasts {
    static let toastID = "settings-diagnostics"
    /// The announced refusals (`SettingsDiagnosticNotices.remembered`), so a launch does not repeat them.
    static let rememberedKey = "settings.diagnosticNotices.announced"
    /// The longest value the toast quotes; Settings and the file hold the rest.
    static let valueLimit = 80

    private let registry: ActionRegistry
    private let defaults = UserDefaults.standard
    private var notices: SettingsDiagnosticNotices
    /// Refusals the last load found that no toast has shown yet.
    private var pending: [SettingsDiagnosticNotices.Notice] = []
    private var shown: CmuxToastHandle?

    init(registry: ActionRegistry) {
        self.registry = registry
        notices = SettingsDiagnosticNotices(remembered: Set(UserDefaults.standard.stringArray(forKey: Self.rememberedKey) ?? []))
    }

    /// Follows `settings`' loads; the controller holds this object for the app's life.
    func follow(_ settings: SettingsController) {
        Task { [weak self] in // task-owner: lives with the settings controller
            await settings.waitForLoad(atLeast: 1)
            for await (diagnostics, file, managed) in ObservationStream({
                (settings.diagnostics, settings.fileRoot, Set(settings.managedKeys.keys).union(settings.managedPolicy.keys))
            }) {
                self?.load(diagnostics, file: file, managed: managed)
            }
        }
        Task { [weak self] in // task-owner: lives with the app; retries a refusal that found no window
            for await _ in NotificationCenter.default.notifications(named: NSWindow.didBecomeKeyNotification) {
                self?.showPending()
            }
        }
    }

    private func load(_ diagnostics: [SettingsDiagnostic], file: JSONValue, managed: Set<String>) {
        let update = notices.update(diagnostics, file: file, managed: managed)
        if update.cleared {
            shown?.dismiss()
            shown = nil
        }
        pending = update.announce
        showPending()
        save()
    }

    private func showPending() {
        let style = SettingsDiagnosticToastStyle.tunable.value
        guard style != .off, let first = pending.first,
              let window = Self.window(style: style, key: NSApp?.keyWindow, main: NSApp?.mainWindow,
                                       ordered: NSApp?.orderedWindows ?? []) else { return }
        shown = show(first, more: pending.count > 1, style: style, in: window)
        notices.announced(pending)
        pending = []
        save()
    }

    /// The window a notice shows in. The key or main window; while the app is inactive it has neither
    /// (AppKit reports both as nil), so a notice that stays until closed goes to the frontmost visible
    /// window that can be main, where the person finds it on coming back. A 12-second toast keeps
    /// waiting for a key window, since it would run out unseen in the background. Before this, a
    /// refusal written while cmux was in the background (an agent's edit, the pair-e2e rig launched
    /// with CMUX_NEXT_NO_ACTIVATE=1) showed nothing until a window became key.
    static func window(style: SettingsDiagnosticToastStyle, key: NSWindow?, main: NSWindow?,
                       ordered: [NSWindow]) -> NSWindow? {
        if let window = key ?? main { return window }
        guard style == .untilClosed else { return nil }
        return ordered.first { $0.isVisible && $0.canBecomeMain && !$0.isMiniaturized }
    }

    private func save() {
        let remembered = notices.remembered.sorted()
        if defaults.stringArray(forKey: Self.rememberedKey) ?? [] != remembered { defaults.set(remembered, forKey: Self.rememberedKey) }
    }

    /// Where the toast's button goes.
    enum Destination: Equatable { case row, shortcuts, file }

    static func destination(_ path: String, file: String? = nil) -> Destination {
        // A theme file's entry with no row (a color, an unknown key, the file itself) shows at the
        // theme file's row.
        if file != nil { return .row }
        if path.isEmpty { return .file }
        if SettingsSchema.descriptor(for: CmuxConfigFile.keyPath(from: path))?.isShownOnSettingsPage == true { return .row }
        return path.hasPrefix("shortcuts.") ? .shortcuts : .file
    }

    private func show(_ notice: SettingsDiagnosticNotices.Notice, more: Bool, style: SettingsDiagnosticToastStyle,
                      in window: NSWindow) -> CmuxToastHandle {
        var message = SettingsDiagnosticStrings.message(notice, valueLimit: Self.valueLimit)
        if more { message += " " + SettingsDiagnosticStrings.more }
        let destination = Self.destination(notice.path, file: notice.file)
        let rowPath = notice.file != nil && SettingsSchema.descriptor(for: CmuxConfigFile.keyPath(from: notice.path))?.isShownOnSettingsPage != true
            ? ThemeFileSetting.configPath.joined(separator: ".") : notice.path
        let action = CmuxToast.Action(title: destination == .file ? SettingsDiagnosticStrings.openFile : SettingsDiagnosticStrings.showInSettings)
        let toast = CmuxToast(id: Self.toastID, message: message, action: action,
                              duration: style == .untilClosed ? CmuxToast.untilClosed : .seconds(12))
        let handle = CmuxToastCenter.shared.show(toast, in: window)
        handle.onAction = { [weak registry = self.registry] in // toast-target-allow: the toast names a refused setting; its button opens that row
            guard let registry else { return }
            switch destination {
            case .row:
                _ = registry.perform("openSettings", invocation: ActionInvocation(arguments: ["setting": .string(rowPath)], origin: .user))
            case .shortcuts:
                _ = registry.perform("openSettings", invocation: ActionInvocation(arguments: ["section": .string("keyboard")], origin: .user))
            case .file:
                _ = registry.perform("palette.openCmuxSettingsFile", invocation: ActionInvocation(origin: .user))
            }
        }
        return handle
    }
}

/// How loud the notice is (Debug Settings, DEV and NIGHTLY; Release shows the default).
nonisolated enum SettingsDiagnosticToastStyle: String, Sendable, CaseIterable, TunableChoice {
    case toast, untilClosed, off

    var tunableTitle: String {
        switch self {
        case .toast: "Toast for 12 seconds"
        case .untilClosed: "Toast until closed"
        case .off: "Off (Settings rows only)"
        }
    }

    static let tunable = Tunable<SettingsDiagnosticToastStyle>.choice(
        "settings.diagnosticToast", SettingsPresentation.tunableSection, "Ignored cmux-next.json values",
        help: "How the app tells the person about a cmux-next.json value this build refuses.",
        default: .off, code: "SettingsDiagnosticToastStyle.tunable")
}

enum SettingsDiagnosticStrings {
    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }

    private static func format(_ key: StaticString, _ value: String.LocalizationValue, _ arguments: any CVarArg...) -> String {
        String(format: text(key, value), arguments: arguments)
    }

    /// The reason is the settings layer's English text, as Settings shows it at the row.
    static func message(_ notice: SettingsDiagnosticNotices.Notice, valueLimit: Int) -> String {
        // A theme file's refusal names that file where cmux-next.json's names cmux-next.json (a file
        // name, the same in every language).
        if let file = notice.file {
            return message(SettingsDiagnosticNotices.Notice(path: notice.path, value: notice.value, message: notice.message), valueLimit: valueLimit)
                .replacingOccurrences(of: "cmux-next.json", with: file)
        }
        if notice.path.isEmpty {
            return format("settings.diagnostic.unreadable", "cmux-next.json could not be read (%@). The last settings that loaded stay in effect.",
                          notice.message)
        }
        guard var value = notice.value else {
            return format("settings.diagnostic.key", "cmux-next.json: %1$@ was ignored: %2$@.", notice.path, notice.message)
        }
        if value.count > valueLimit { value = String(value.prefix(valueLimit)) + "…" }
        return format("settings.diagnostic.value", "cmux-next.json: %1$@ = %2$@ was ignored: %3$@.", notice.path, value, notice.message)
    }

    static var more: String { text("settings.diagnostic.more", "Settings lists the other ignored values.") }
    static var showInSettings: String { text("settings.diagnostic.showInSettings", "Show in Settings") }
    static var openFile: String { text("settings.diagnostic.openFile", "Open File") }
}
