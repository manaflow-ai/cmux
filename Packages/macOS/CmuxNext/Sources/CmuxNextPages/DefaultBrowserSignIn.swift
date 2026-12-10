public import AppKit
public import Foundation
import CmuxNextCompat
public import Foundation

/// Opens a model/account sign-in page in the user's macOS default browser (never inside cmux
/// unless cmux itself is their default browser). Returns `nil` when opening the default browser fails.
@MainActor
public enum DefaultBrowserSignIn {
    public static func isCmuxDefault(for url: URL, main: Bundle = .main) -> Bool {
        guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return false }
        if app.standardizedFileURL == main.bundleURL.standardizedFileURL { return true }
        guard let id = Bundle(url: app)?.bundleIdentifier, let mine = main.bundleIdentifier else { return false }
        return id == mine
    }

    public static func open(_ url: URL, inCmux: () -> (@MainActor () -> Void)?) -> (@MainActor () -> Void)? {
        if isCmuxDefault(for: url) { return inCmux() }
        LinkRouter.shared.record("system:" + url.absoluteString)
        #if DEBUG
        if LinkRouter.shared.recordsExternalOpens { return {} }
        #endif
        guard NSWorkspace.shared.openInForeground(url) else { return nil }
        return {}
    }

    public static func openCallback(
        _ url: URL,
        scope: () -> Bool,
        opened: @MainActor (@escaping @MainActor () -> Void) -> Void,
        inCmux: () async -> Bool
    ) async -> Bool {
        guard scope() else { return false }
        if !isCmuxDefault(for: url) {
            guard let back = open(url, inCmux: { nil }) else { return false }
            opened(back)
            return true
        }
        return await inCmux()
    }
}
