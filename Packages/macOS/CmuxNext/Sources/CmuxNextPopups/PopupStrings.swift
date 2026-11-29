import Foundation

/// Strings of the popup windows (Resources/Popups.xcstrings).
nonisolated enum PopupStrings {
    /// Popup window title while the page has no title and no address yet
    /// (Chrome's `IDS_DEFAULT_TAB_TITLE`).
    static var popupUntitled: String {
        String(localized: "popup.untitledPage", defaultValue: "Untitled", table: "Popups", bundle: .localizedModule)
    }

    /// A sign-in window's way back to its start page after the page went to another site (a provider's login).
    static var backToSignIn: String {
        String(localized: "popup.backToSignIn", defaultValue: "Back to sign-in", table: "Popups", bundle: .localizedModule)
    }
}
