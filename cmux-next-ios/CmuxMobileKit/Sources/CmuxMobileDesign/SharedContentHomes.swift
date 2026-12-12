/// Where one piece of UIKit content lives when SwiftUI shows it from several representables at
/// once: a terminal tab's controller or a browser tab's web view. A page's representable is a
/// home. The newest home takes the content (a tab shown again, a page put in another's place),
/// and a home that goes while it holds the content hands it to the newest home still there.
///
/// SwiftUI can make a page's representable twice in one update and drop the extra one last:
/// on iPhone Duo, unfolding swaps the Workspaces stack for a split view, and the page that
/// stayed was left empty because the content went with the dropped one.
public struct SharedContentHomes<Home: AnyObject> {
    private struct Entry {
        weak var home: Home?
    }

    private var entries: [Entry] = []

    public init() {}

    /// A new home, which takes the content.
    public mutating func claim(_ home: Home) {
        drop(home)
        entries.append(Entry(home: home))
    }

    /// `home` goes. Returns the home that takes the content next: the newest one left, when
    /// `home` held the content; nil when it did not, or no home is left.
    public mutating func release(_ home: Home, held: Bool) -> Home? {
        drop(home)
        return held ? entries.last?.home : nil
    }

    /// The homes still there, oldest first.
    public var homes: [Home] { entries.compactMap(\.home) }

    private mutating func drop(_ home: Home) {
        entries.removeAll { $0.home == nil || $0.home === home }
    }
}
