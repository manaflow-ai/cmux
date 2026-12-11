import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// One clip move realizes the list's rows once. AppKit tells the list about a move twice inside the clip's one bounds
/// change: it asks the document view for the move's content (`prepareContent(in:)`), then posts the clip's bounds
/// notification. Both ran `realizeVisibleRows`: the second pass found no row to add and still pruned, followed the
/// stuck header and the group lines and hit-tested the hover again (62 of 185 realize samples while Aziz scrolled 1,450
/// workspaces, 2026-12-07).
@MainActor @Suite struct SidebarScrollTickRealizeTests {
    private typealias Harness = SidebarRowGeometryTests.Harness

    /// Scroll realize passes `body` ran. Synchronous on the main actor, so no other test's passes land in it.
    private func realizes(_ body: () -> Void) -> Int {
        let before = SidebarPerfCounters.count(.scrollRealizes)
        body()
        return SidebarPerfCounters.count(.scrollRealizes) - before
    }

    private func move(_ h: Harness, to y: CGFloat) {
        let clip = h.sidebar.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: y))
        h.sidebar.scrollView.reflectScrolledClipView(clip)
    }

    /// The rows in the realization rect that have no view.
    private func missing(_ list: SidebarListView) -> [SidebarRowKey] {
        let realize = list.realizationRect()
        return list.displayed.rows.filter { realize.intersects(list.frame(for: $0)) && list.rowViews[$0.key] == nil }.map(\.key)
    }

    /// AppKit's two calls for one move, in its order: the move's rows are realized by the first, and the notification
    /// for the same clip bounds does not realize them again.
    @Test func aMoveAppKitAskedContentForIsRealizedOnce() throws {
        let h = SidebarRowGeometryTests.make(400)
        defer { h.window.close() }
        let clip = h.sidebar.scrollView.contentView
        // The clip moves with its own notification held back, so the two calls below are the only ones for this move.
        clip.postsBoundsChangedNotifications = false
        clip.setBoundsOrigin(NSPoint(x: 0, y: 700))
        clip.postsBoundsChangedNotifications = true
        let passes = realizes {
            h.list.prepareContent(in: clip.bounds)
            // global-notice-allow: the list's one clip observer (SidebarView.swift:373) listens on the default center and takes no center, as AppKit posts a clip's bounds change there; posted on the main thread, the object is this suite's own clip view
            NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip)
        }
        #expect(passes == 1, "one clip move ran \(passes) realize passes")
        #expect(missing(h.list).isEmpty, "rows in range have no view: \(missing(h.list))")
    }

    /// A real clip move, whatever AppKit calls for it in this window: one pass, and the rows in range have views.
    @Test func aClipMoveRealizesOnce() throws {
        let h = SidebarRowGeometryTests.make(400)
        defer { h.window.close() }
        for y in [300.0, 900.0, 1_500.0, 600.0] {
            let passes = realizes { move(h, to: y) }
            #expect(passes == 1, "the move to \(y) ran \(passes) realize passes")
            #expect(missing(h.list).isEmpty, "at \(y) rows in range have no view: \(missing(h.list))")
        }
    }

    /// The skip is for the one move AppKit asked about: an ask at rest (AppKit prepares ahead while idle) does not
    /// make the next move's notification skip, and neither does a move back to the bounds an earlier ask saw.
    @Test func anAskAtRestNeverSkipsALaterMove() throws {
        let h = SidebarRowGeometryTests.make(400)
        defer { h.window.close() }
        let clip = h.sidebar.scrollView.contentView
        move(h, to: 400)
        h.list.prepareContent(in: clip.bounds) // at rest: no notification follows it
        move(h, to: 2_000)
        #expect(missing(h.list).isEmpty, "after an ask at rest the next move realized nothing: \(missing(h.list))")
        move(h, to: 400)
        #expect(missing(h.list).isEmpty, "the move back realized nothing: \(missing(h.list))")
        // A notification alone (no ask) for bounds an ask saw two moves ago still realizes.
        // global-notice-allow: the list's one clip observer (SidebarView.swift:373) listens on the default center and takes no center, as AppKit posts a clip's bounds change there; posted on the main thread, the object is this suite's own clip view
        let passes = realizes { NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip) }
        #expect(passes == 1, "a notification with no ask before it ran \(passes) realize passes")
    }
}
