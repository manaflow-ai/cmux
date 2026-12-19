import Foundation

/// How Reload recovers a CEF page (`CEFTab.reload(bypassingCache:)`).
enum CEFTabReloadPlan: Equatable {
    /// Chromium reloads its current (last committed) entry.
    case reloadEntry
    /// Load this URL (the page died before any load committed).
    case load(URL)

    init(crashed: Bool, committedURL: URL?, url: URL?) {
        // With a committed entry Chromium reloads it (history kept); only a
        // page that died before its first commit is loaded by URL.
        guard crashed, committedURL == nil, let url else { self = .reloadEntry; return }
        self = .load(url)
    }
}
