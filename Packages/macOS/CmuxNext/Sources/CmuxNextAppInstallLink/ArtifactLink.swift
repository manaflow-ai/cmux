public import AppKit
public import CmuxNextDaemon
import CmuxNextDesign
public import Foundation
import os

/// An artifact link (`cmux://artifact/<id>`, or `https://cmux.com/deeplink/artifact?id=<id>` from a
/// GitHub PR body; Rust `deep_link::artifact_link` reads both, the app's `DeepLink.artifactID`).
/// Leo (2026-12-15): "for a lot of these 84837 for example i have no idea what that does and there's
/// no screenshot and no way to try out the thing."
/// Like ``AppInstallLink`` the app only forwards the id to the bundled `cmux artifact open ID --json`,
/// which exports that version from this Mac's store and prints the file's path; the caller opens the
/// file (the file pages, beside the focused pane), so it opens as the kind it is. A link carries no
/// path and no content: it opens only what this Mac's store already has.
@MainActor
public struct ArtifactLink {
    public init() {}
    private static let toastID = "artifact-link"
    /// An export copies one file (and its bundled assets) out of the local store.
    private static let timeout: Duration = .seconds(30)

    /// Exports artifact `id` through `bundled` and hands the file to `openFile`; a link that cannot
    /// open says why in `window`.
    public static func open(_ id: String, bundled: BundledExecutable, window: NSWindow?, openFile: @escaping @MainActor (URL) -> Void) {
        Task { // task-owner: none; one bounded CLI run, then one open
            switch await export(id, bundled: bundled) {
            case .success(let path): openFile(URL(fileURLWithPath: path))
            case .failure(let reason): show(ArtifactLinkStrings.failed(id, reason: reason.text), in: window)
            }
        }
    }

    private struct Reason: Error { let text: String }

    /// The exported file's path, or why there is none.
    private static func export(_ id: String, bundled: BundledExecutable) async -> Result<String, Reason> {
        guard let cli = await bundled.resolve() else { return .failure(Reason(text: ArtifactLinkStrings.noCLI)) }
        guard let result = await BundledCLIRun.run(cli, ["artifact", "open", id, "--json"], timeout: timeout) else {
            return .failure(Reason(text: ArtifactLinkStrings.didNotFinish))
        }
        return await parse(result)
    }

    /// `{"ok":true,"path":…}` on success; else the CLI's error, `{"code":…,"message":…}` on stderr (or a
    /// `{"error":{"message":…}}` envelope), or its last stderr line.
    @concurrent private static func parse(_ result: ProcessResult) async -> Result<String, Reason> {
        let object = (try? JSONSerialization.jsonObject(with: result.status == 0 ? result.stdout : result.stderr)) as? [String: Any]
        if result.status == 0, let path = object?["path"] as? String, path.hasPrefix("/") { return .success(path) }
        let message = ((object?["error"] as? [String: Any])?["message"] as? String)
            ?? (object?["message"] as? String)
            ?? BundledCLIRun.lastLine(result.stderr) ?? "cmux artifact open exited \(result.status)"
        return .failure(Reason(text: message))
    }

    private static func show(_ message: String, in window: NSWindow?) {
        guard let window = window ?? NSApp.keyWindow ?? NSApp.mainWindow else {
            Logger(subsystem: "com.cmuxterm.app.next", category: "artifact-link").info("artifact link: \(message, privacy: .public)")
            return
        }
        // The person clicked the link and waits for its page: the reason it did not open shows in its place,
        // whoever ran the open (a link click reaches the app as the CLI or a socket call, a background cause).
        _ = CmuxToastCenter.shared.show(CmuxToast(id: toastID, message: message, duration: .seconds(10), cause: .person),
                                        in: window)
    }
}

/// The artifact link's refusals (Resources/AppInstallLink.xcstrings).
enum ArtifactLinkStrings {
    private static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, table: "AppInstallLink", bundle: .localizedModule)
    }

    static var noCLI: String { text("artifactLink.noCLI", "this build does not include the cmux CLI") }
    static var didNotFinish: String { text("artifactLink.didNotFinish", "it did not finish in time") }

    static func failed(_ id: String, reason: String) -> String {
        text("artifactLink.failed", "Could not open artifact \(id): \(reason)")
    }
}
