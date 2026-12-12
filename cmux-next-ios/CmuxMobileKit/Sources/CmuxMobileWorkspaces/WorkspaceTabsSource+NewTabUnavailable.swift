#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import OSLog

/// (+) never hides (Aziz, 2026-12-09: "The + button in horizontal tabs often disappears when the
/// connection isn't active ... We shouldn't hide the + button in those cases. If the user tries
/// to make a new tab when [the app] physically can't, we show a toast"). With no kind to offer,
/// TabsKit keeps (+) where it is and a tap comes here: the toast says why and what happens next,
/// with the error haptic every other refused tap has. Only what the phone physically can't do
/// (no link, the workspace not listed yet): never a phone-only rule (T45).
extension WorkspaceTabsSource {
    public func newTabUnavailable() {
        let block = newTabBlock()
        tabsLog.info("new tab tapped with nothing to make on \(self.macName, privacy: .public): \(String(describing: block), privacy: .public)")
        show(Self.newTabRefusal(block, macName: macName))
        CmuxMobileTheme.standard.haptics.error()
    }

    /// Why (+) makes nothing now: the workspace not listed yet, no backend, or what the Mac's
    /// backend says of its link. Asking redials a link left idle (`newTabBlock(on:)`).
    func newTabBlock() -> NewTabBlock {
        guard let workspace = workspaceSnapshot, store.workspace(id: workspaceID) != nil else { return .loading }
        guard let creator else { return .notConnected }
        // The backend sees no block yet offers no kind: the Mac's list is still coming.
        return creator.backend.newTabBlock(on: workspace.macID) ?? .loading
    }

    /// The toast for `block`, in the Mac's name (`NewTabFailure`).
    static func newTabRefusal(_ block: NewTabBlock, macName: String) -> String {
        NewTabFailure.text(block, macName: macName)
    }
}

/// The words for a (+) tap that made no tab: the answer to what the person just did, never a state shown
/// on its own. What is wrong, then what happens or what to do.
enum NewTabFailure {
    static func text(_ block: NewTabBlock, macName: String) -> String {
        switch block {
        case .notConnected:
            String(localized: "mobile.tabs.newTab.refusal.notConnected",
                   defaultValue: "Not connected to \(macName). Open cmux on \(macName) to connect.", bundle: .module)
        case .reconnecting:
            String(localized: "mobile.tabs.newTab.refusal.reconnecting",
                   defaultValue: "Not connected to \(macName). Reconnecting…", bundle: .module)
        case .offline:
            String(localized: "mobile.tabs.newTab.refusal.offline",
                   defaultValue: "\(macName) is offline. Open cmux on \(macName) to connect.", bundle: .module)
        case .loading:
            String(localized: "mobile.tabs.newTab.refusal.loading",
                   defaultValue: "\(macName) is still loading this workspace. New tabs open once it's loaded.", bundle: .module)
        case .signedOut:
            String(localized: "mobile.tabs.newTab.refusal.signedOut",
                   defaultValue: "Your session expired. Sign in again to open tabs on \(macName).", bundle: .module)
        }
    }
}
#endif
