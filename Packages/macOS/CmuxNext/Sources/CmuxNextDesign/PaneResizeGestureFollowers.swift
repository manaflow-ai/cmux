public import AppKit
import ObjectiveC

/// The views of one window that follow a person's resize drag (``PaneResizeGestureFollowing``), each listed while it is in
/// the window: a conformer calls ``PaneResizeGestureFollowing/paneResizeGestureFollowerWillMove(toWindow:)`` from its
/// `viewWillMove(toWindow:)`. A divider drag's or a window live resize's start (`ScreenContentView`) takes the listed
/// followers that are inside the panes it moves: each one's ancestors are compared by identity with the panes' contents,
/// with no cast, and no other view of the panes is read.
///
/// Before the list the start walked every view of every displayed pane and cast each one to the protocol. A view class's
/// first cast scans every conformance record in the app's images (`swift_conformsToProtocolMaybeInstantiateSuperclasses`),
/// so the first resize of a launch paid once for each class in its panes: 7-8 ms of the first window drag's start, between
/// the press and the first drag event, against 0-1 ms for later drags (1 ms samples, a fleet host, 2026-11-28). A pane opened
/// later paid again for its new classes.
///
/// The list is the window's, not a layout root's: a pane moved to another workspace of the same window keeps its window
/// and is never told it moved, and a parked workspace's root stays in the window. Where a follower is counts at the
/// start, not where it was when it joined.
@MainActor
public final class PaneResizeGestureFollowers {
    private struct Entry {
        weak var view: (any PaneResizeGestureFollowing)?
    }

    /// The key of a window's list (an associated object of the window).
    private static let windowKey = UnsafeMutableRawPointer.allocate(byteCount: 1, alignment: 1)

    private var entries: [Entry] = []

    private init() {}

    /// `window`'s list; nil until a follower joined it.
    public static func listed(in window: NSWindow) -> PaneResizeGestureFollowers? {
        objc_getAssociatedObject(window, windowKey) as? PaneResizeGestureFollowers
    }

    static func join(_ view: any PaneResizeGestureFollowing, window: NSWindow) {
        let list = listed(in: window) ?? {
            let made = PaneResizeGestureFollowers()
            objc_setAssociatedObject(window, windowKey, made, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
            return made
        }()
        list.entries.removeAll { $0.view == nil || $0.view === view }
        list.entries.append(Entry(view: view))
    }

    static func leave(_ view: any PaneResizeGestureFollowing, window: NSWindow) {
        listed(in: window)?.entries.removeAll { $0.view == nil || $0.view === view }
    }

    /// The listed followers that are one of `roots` or under one (each a displayed pane's content), in `roots`' order,
    /// and within one root in the order they joined. `examined` counts the followers it read.
    public func followers(under roots: [NSView], examined: inout Int) -> [any PaneResizeGestureFollowing] {
        guard !roots.isEmpty else { return [] }
        var rank: [ObjectIdentifier: Int] = [:]
        for (index, root) in roots.enumerated() where rank[ObjectIdentifier(root)] == nil {
            rank[ObjectIdentifier(root)] = index
        }
        var found: [(rank: Int, order: Int, view: any PaneResizeGestureFollowing)] = []
        for entry in entries {
            guard let view = entry.view else { continue }
            examined += 1
            var ancestor: NSView? = view
            while let current = ancestor {
                if let index = rank[ObjectIdentifier(current)] {
                    found.append((index, found.count, view))
                    break
                }
                ancestor = current.superview
            }
        }
        return found.sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }.map(\.view)
    }
}

public extension PaneResizeGestureFollowing {
    /// Takes this view off its window's list and puts it on `newWindow`'s (``PaneResizeGestureFollowers``). Call it from
    /// `viewWillMove(toWindow:)`; a follower that never does hears no drag.
    func paneResizeGestureFollowerWillMove(toWindow newWindow: NSWindow?) {
        guard newWindow !== window else { return }
        if let window { PaneResizeGestureFollowers.leave(self, window: window) }
        if let newWindow { PaneResizeGestureFollowers.join(self, window: newWindow) }
    }
}
