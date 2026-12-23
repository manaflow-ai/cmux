import AppKit
import CmuxNextCompat
import CmuxNextWakeups
public import Foundation

/// Open cmux Classic (the app menu, the palette, `cmux settings open-classic`): Classic opens beside this app, which
/// keeps running. Switch to cmux Classic (``switchToClassic()``) puts it in this app's place instead.
extension UpdaterService {
    /// Whether this build carries Classic; a menu without it leaves the row out.
    public static let carriesClassic = ClassicApp.isCarried()

    /// Why Open cmux Classic cannot run here, else nil.
    public var openClassicUnavailableReason: String? {
        Self.carriesClassic ? nil : UpdaterStrings.classicAppMissing
    }

    /// Opens Classic, or brings it forward when it runs. Answers what the person reads when it did not open.
    public func openClassic() async -> String? {
        // A second pick while the first one still copies: that one opens Classic.
        guard !classicOpening else { return nil }
        classicOpening = true
        defer { classicOpening = false }
        guard let classic = try? await work.run(.userBlocking, mayBlock: .files, { ClassicApp() }) else {
            return UpdaterStrings.classicAppMissing
        }
        // Its own copy may be older than the one this app now carries; the next launch takes the new one.
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: classic.bundleIdentifier).first,
           let url = running.bundleURL {
            return await launchClassic(url)
        }
        let source = identity.bundleIdentifier
        do {
            let app = try await work.run(.userBlocking, mayBlock: .files) { try classic.prepare(preferencesOf: source) }
            log.append("classic: opening \(classic.version) as \(classic.bundleIdentifier)\(classic.copied ? "" : ", its data copied")")
            return await launchClassic(app)
        } catch ClassicAppError.copy(let reason) {
            log.append("classic: its data could not be copied: \(reason)")
            return UpdaterStrings.classicAppCopyFailed
        } catch {
            log.append("classic: it could not be made ready: \(error)")
            return UpdaterStrings.classicAppOpenFailed
        }
    }

    private func launchClassic(_ app: URL) async -> String? {
        let opened = await withCheckedContinuation { (done: CheckedContinuation<Bool, Never>) in
            NSWorkspace.shared.openApplicationInBackground(at: app) { done.resume(returning: $0) }
        }
        if !opened { log.append("classic: macOS did not open \(app.path)") }
        return opened ? nil : UpdaterStrings.classicAppOpenFailed
    }
}

nonisolated extension UpdaterStrings {
    static var classicAppMissing: String { text("updater.classicApp.missing", "This build does not include cmux Classic.") }
    static var classicAppCopyFailed: String {
        text("updater.classicApp.copyFailed", "Your cmux Classic data could not be copied, so Classic did not open. The original data was not changed.")
    }
    static var classicAppOpenFailed: String { text("updater.classicApp.openFailed", "cmux Classic could not be opened. Try again.") }
}
