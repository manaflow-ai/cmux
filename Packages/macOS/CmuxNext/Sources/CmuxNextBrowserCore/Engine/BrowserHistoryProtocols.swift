public import Foundation

/// Pages that can return a saved history snapshot (`BrowserRestoreState`), including hibernated placeholders.
@MainActor
public protocol BrowserRestorableHistorySource: AnyObject {
    @MainActor func savedHistoryState() -> BrowserRestoreState?
}

/// Pages that can save their history for hibernation: the App closes the
/// page and later recreates it from the state.
@MainActor
public protocol BrowserHibernationSource: BrowserRestorableHistorySource {
    /// The history to recreate this page with, or nil when this engine or
    /// build cannot restore it (then the page is not hibernated, because a
    /// reload into a blank history would lose back/forward).
    @MainActor func hibernationState() -> BrowserRestoreState?
    /// True when this engine and build can restore a saved history.
    @MainActor var supportsHibernation: Bool { get }
    /// The shown document came from a form submission (a POST; the saved
    /// session's current entry carries `formPost`): waking would load it
    /// again, so the page never hibernates (BR-R1).
    @MainActor var showsFormSubmission: Bool { get }
    /// The shown site may show notifications (its notifications permission is Allow): a
    /// hibernated page shows none, so the idle timeout keeps it (Chrome's kNotificationsEnabled).
    @MainActor var allowsNotifications: Bool { get }
}

extension BrowserHibernationSource {
    @MainActor public func savedHistoryState() -> BrowserRestoreState? { hibernationState() }
}

extension BrowserRestoreState {
    /// The back/forward history `page` can be recreated from (Duplicate Tab,
    /// Reopen Closed Tab): a hibernated page's saved state, else what a live
    /// page saves now.
    @MainActor public static func history(of page: any BrowserTab) -> BrowserRestoreState? {
        (page as? any BrowserRestorableHistorySource)?.savedHistoryState()
    }
}

/// Blank restored WebKit page held by `BrowserHistoryStarts` until its saved daemon history arrives.
@MainActor
public protocol BrowserHistoryStartTab: BrowserTab {
    var hasNativeURL: Bool { get }
    var currentHistoryURLString: String? { get }
    @discardableResult func restore(_ state: BrowserRestoreState) -> Bool
}
