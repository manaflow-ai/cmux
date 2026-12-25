public import AppKit
public import Foundation
import os

/// Output of one bounded CLI invocation passed to ``AppInstallLink``.
public nonisolated struct AppInstallLinkCLIRunOutput: Sendable {
    public var status: Int32
    public var stdout: Data
    public var stderr: Data
    public init(status: Int32, stdout: Data, stderr: Data) { self.status = status; self.stdout = stdout; self.stderr = stderr }
}

/// cmux.com's Open in cmux button: `cmux://apps/install?repo=github.com%2FOWNER%2FREPO&commit=SHA`.
/// Leo (2026-11-17), on an import that left the look unchanged: "you should be doing these for me".
/// The app only forwards the link to the bundled `cmux apps install-link URL`, which checks it (a
/// repo and a 40-hex commit, nothing else) and installs through the same path as `cmux apps
/// install`: the registry review, the pinned commit, the receipt and the undo. A link never
/// installs on its own: a theme or snippet comes back as the CLI's consent card, shown here, and
/// only the person's Install runs it with `--yes`; an extension asks with the app's own card.
@MainActor
public struct AppInstallLink {
    public init() {}
    private static let toastID = "app-install-link"
    /// The CLI fetches the repository at the pinned commit; an extension's card waits on the person.
    private static let timeout: Duration = .seconds(240)

    /// Whether `url` is an install link for this build's scheme (or the `cmux` scheme cmux.com writes):
    /// `apps/install` (an extension, theme or snippet) or `setups/install` (a setup repo).
    public static func matches(_ url: URL, linkScheme: String) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == linkScheme.lowercased() || scheme == "cmux" else { return false }
        return Kind(url) != nil
    }

    /// Which install a link names, and the CLI words for it.
    private enum Kind {
        case apps, setups
        init?(_ url: URL) {
            switch url.host()?.lowercased() {
            case "apps": self = .apps
            case "setups": self = .setups
            default: return nil
            }
        }
        /// `cmux apps install-link` or `cmux setup install-link`, which check the link.
        var link: [String] { self == .apps ? ["apps", "install-link"] : ["setup", "install-link"] }
        /// The install the person's yes runs on the pinned reference.
        var install: [String] { self == .apps ? ["apps", "install"] : ["setup", "install"] }
    }

    /// Runs the link through the supplied CLI hooks, showing its progress, card and outcome in `window`.
    public static func open(_ link: String,
                            resolveCLI: @escaping @Sendable () async -> URL?,
                            runCLI: @escaping @Sendable (URL, [String], Duration) async -> AppInstallLinkCLIRunOutput?,
                            window: NSWindow?,
                            presentToast: @escaping @MainActor @Sendable (_ id: String, _ message: String, _ duration: Duration, _ window: NSWindow) -> Void,
                            askConsent: @escaping @MainActor @Sendable (_ title: String, _ lines: [String], _ cancel: String, _ confirm: String, _ window: NSWindow?) async -> Bool) {
        show(AppInstallLinkStrings.reading, in: window, duration: timeout, presentToast: presentToast)
        Task { await install(link, resolveCLI: resolveCLI, runCLI: runCLI, window: window, presentToast: presentToast, askConsent: askConsent) } // task-owner: none; two bounded CLI runs and one dialog
    }

    private static func install(_ link: String,
                                resolveCLI: @escaping @Sendable () async -> URL?,
                                runCLI: @escaping @Sendable (URL, [String], Duration) async -> AppInstallLinkCLIRunOutput?,
                                window: NSWindow?,
                                presentToast: @escaping @MainActor @Sendable (String, String, Duration, NSWindow) -> Void,
                                askConsent: @escaping @MainActor @Sendable (String, [String], String, String, NSWindow?) async -> Bool) async {
        guard let kind = URL(string: link).flatMap(Kind.init) else { return }
        guard let cli = await resolveCLI() else { return show(AppInstallLinkStrings.noCLI, in: window, duration: .seconds(12), presentToast: presentToast) }
        guard let first = await runCLI(cli, kind.link + [link, "--json"], timeout) else {
            return show(AppInstallLinkStrings.failed(AppInstallLinkStrings.didNotFinish), in: window, duration: .seconds(12), presentToast: presentToast)
        }
        if first.status == 0 { return show(await summary(first.stdout), in: window, duration: .seconds(8), presentToast: presentToast) }
        guard let consent = await Consent.parse(first.stderr) else {
            return show(AppInstallLinkStrings.failed(await reason(first)), in: window, duration: .seconds(12), presentToast: presentToast)
        }
        guard await askConsent(AppInstallLinkStrings.title, consent.lines, AppInstallLinkStrings.cancel, AppInstallLinkStrings.install, window) else { return }
        show(AppInstallLinkStrings.reading, in: window, duration: timeout, presentToast: presentToast)
        guard let second = await runCLI(cli, kind.install + [consent.reference, "--yes"], timeout) else {
            return show(AppInstallLinkStrings.failed(AppInstallLinkStrings.didNotFinish), in: window, duration: .seconds(12), presentToast: presentToast)
        }
        let outcome = second.status == 0 ? await summary(second.stdout) : AppInstallLinkStrings.failed(await reason(second))
        show(outcome, in: window, duration: .seconds(10), presentToast: presentToast)
    }

    /// The CLI's `community.needs_consent` (`details.card`) or `setup.needs_consent` (`details.text`)
    /// refusal: the card it would print, and the pinned reference. Parsed off the main actor: stderr is a
    /// process's output, so its size is not bounded here.
    private nonisolated struct Consent: Sendable {
        let lines: [String]
        let reference: String

        @concurrent static func parse(_ stderr: Data) async -> Consent? { Consent(stderr) }

        init?(_ stderr: Data) {
            guard let line = AppInstallLink.lastLine(stderr),
                  let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let code = object["code"] as? String, code == "community.needs_consent" || code == "setup.needs_consent",
                  let details = object["details"] as? [String: Any],
                  let card = (code == "setup.needs_consent" ? details["text"] : details["card"]) as? String,
                  let reference = details["reference"] as? String,
                  !reference.isEmpty, !reference.hasPrefix("-") else { return nil }
            lines = card.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            self.reference = reference
        }
    }

    /// What the CLI said it installed: the receipt's name from `--json`, else its first line
    /// (`installed theme Teal Twin (…)`).
    private static func summary(_ stdout: Data) async -> String {
        let parts = await summaryParts(stdout)
        return parts.installed.map { AppInstallLinkStrings.installed($0) } ?? parts.firstLine
    }

    /// The installed name from a `--json` receipt (empty when it names none; nil when stdout is not JSON), and
    /// stdout's first line. Off the main actor: stdout is a process's output, so its size is not bounded here.
    @concurrent nonisolated private static func summaryParts(_ stdout: Data) async -> (installed: String?, firstLine: String) {
        let text = String(decoding: stdout, as: UTF8.self)
        if let object = try? JSONSerialization.jsonObject(with: stdout) as? [String: Any] {
            let receipt = (object["receipt"] ?? object["installed"]) as? [String: Any]
            let name = (receipt?["name"] ?? object["name"] ?? object["id"]) as? String
            return (name ?? "", text)
        }
        return (nil, text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text)
    }

    /// The CLI's own message: its JSON error's `message`, else its last line. Off the main actor: the output is a
    /// process's, so its size is not bounded here.
    nonisolated static func lastLine(_ data: Data) -> String? {
        String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).reversed()
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
    }

    @concurrent nonisolated private static func reason(_ result: AppInstallLinkCLIRunOutput) async -> String {
        guard let line = lastLine(result.stderr) else { return lastLine(result.stdout) ?? "exit \(result.status)" }
        if let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let message = object["message"] as? String {
            return message.split(whereSeparator: \.isNewline).first.map(String.init) ?? message
        }
        return line
    }

    private static func show(_ message: String, in window: NSWindow?, duration: Duration,
                             presentToast: @MainActor (String, String, Duration, NSWindow) -> Void) {
        guard let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
            Logger(subsystem: "com.cmuxterm.app.next", category: "app-install-link").info("install link: \(message, privacy: .public)")
            return
        }
        presentToast(toastID, message, duration, window)
    }
}

enum AppInstallLinkStrings {
    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "AppInstallLink", bundle: .localizedModule)
    }

    static var title: String { text("appInstallLink.title", "Install from a link?") }
    static var install: String { text("appInstallLink.install", "Install") }
    static var cancel: String { text("appInstallLink.cancel", "Cancel") }
    static var reading: String { text("appInstallLink.reading", "Reading what the link installs…") }
    static var noCLI: String { text("appInstallLink.noCLI", "This build does not include the cmux CLI.") }
    static var didNotFinish: String { text("appInstallLink.didNotFinish", "it did not finish in time") }

    static func installed(_ name: String) -> String {
        String(format: text("appInstallLink.installed", "Installed %@."), name)
    }

    static func failed(_ why: String) -> String {
        String(format: text("appInstallLink.failed", "Not installed: %@"), why)
    }
}
