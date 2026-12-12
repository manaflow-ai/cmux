public import AppKit

public extension NSWindow {
    /// Calls `change` when the keyboard leaves this window's family (the window, its child windows and sheets) after
    /// the family held it (true), and when it comes back (false); nil stops it. One watcher per window.
    ///
    /// The window's one key tracker reads the app's key and activation notices once per main-actor turn, so a watcher
    /// adds no observers of its own. A popup of the window's own (a child panel) taking the keys keeps them in the family.
    ///
    /// ```swift
    /// launcher.watchKeyFamily { [weak launcher] left in if left { launcher?.orderOut(nil) } }
    /// ```
    ///
    /// - Parameter change: Told true when the keyboard left the family, false when it came back.
    func watchKeyFamily(_ change: (@MainActor (Bool) -> Void)?) {
        WindowKeyFamily.of(self).onInactiveChange = change
    }

    /// Tells `follower` (held weakly) each time the keyboard leaves this window's family or comes back, as
    /// ``watchKeyFamily(_:)`` does its one watcher; any number of views may follow. It adds no observers of its own.
    func followKeyFamily(_ follower: any KeyFamilyFollowing) {
        WindowKeyFamily.of(self).follow(follower)
    }

    /// `follower` stops following (it moves to another window); a freed follower needs no call.
    func unfollowKeyFamily(_ follower: any KeyFamilyFollowing) {
        WindowKeyFamily.existing(of: self)?.unfollow(follower)
    }

    /// Whether the window looks inactive now: the keyboard left its family after the family held it.
    var keyFamilyLooksInactive: Bool { WindowKeyFamily.existing(of: self)?.isInactive ?? false }
}

/// A view that follows its window's key look (``NSWindow/followKeyFamily(_:)``): a view that draws another process's
/// picture and must tell it when the window stops being the one the person types into.
@MainActor
public protocol KeyFamilyFollowing: AnyObject {
    /// The keyboard left the window's family (true) or came back (false).
    func keyFamilyChanged(inactive: Bool)
}
