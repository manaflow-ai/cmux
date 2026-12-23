import AppKit
import CmuxNextDesign
import QuartzCore

// A workspace row's title changes from the title it showed: a rename rolls the old words out and the new in, and a first
// name over the loading bar crossfades in as the bar fades (`WorkspaceRowView.configure`, from `lastTitle`). In today's
// list the row's view keeps `lastTitle` while it stays realized, and a view realized fresh (a row scrolled near) starts
// with none, so it shows its title at once. The Metal list keeps the same: the title each row showed while within the
// rows the list would realize (`titles.shown`), handed to the template it draws from and to the view it realizes when the
// row turns live. A row's template taken from another row, or a view dequeued for it, started with no title (its
// `prepareForReuse`), so a visible row's rename showed the new words at once (verifier-1, item 3).
/// The title each workspace row showed last while within the rows the list would realize (`shown`), for a row whose
/// title changed in this turn the one before (`before`), and the clip and layout `shown` was last pruned for.
struct SidebarMetalTitles {
    var shown: [SidebarRowKey: String] = [:], before: [SidebarRowKey: String] = [:]
    var prunedFor: CGRect?
}

extension SidebarMetalList {
    /// The title `key`'s row showed last, if it stayed within the rows the list would realize since.
    func shownTitle(_ key: SidebarRowKey, in list: SidebarListView) -> String? {
        pruneShownTitles(list)
        return titles.shown[key]
    }

    /// Gives `view` (`key`'s template, about to be configured) the title the row showed, as the row's view in today's list
    /// has it; returns that title.
    func templateTitle(_ view: SidebarRowView, _ key: SidebarRowKey, in list: SidebarListView) -> String? {
        guard let titled = view as? WorkspaceRowView else { return nil }
        let before = shownTitle(key, in: list)
        if titled.lastTitle != before { titled.lastTitle = before }
        return before
    }

    /// `view` (`key`'s template) was configured: it shows its title now; a title that changed is where a view the row
    /// realizes in this turn starts (`startTitle`).
    func titleDrawn(_ view: SidebarRowView, _ key: SidebarRowKey, before: String?) {
        guard let titled = view as? WorkspaceRowView else { return }
        let now = titled.title.stringValue
        titles.shown[key] = now
        if let before, before != now { titles.before[key] = before }
    }

    /// A view the list realizes for `key` (`realizeKept`) starts from the title the row showed: the one before this
    /// turn's change, else the one it shows. None for a row the Metal list has not drawn within reach.
    func startTitle(of view: SidebarRowView, _ key: SidebarRowKey) {
        guard let titled = view as? WorkspaceRowView else { return }
        titled.lastTitle = titles.before.removeValue(forKey: key) ?? titles.shown[key]
    }

    /// Lets go of the titles of rows past the rows the list would realize (`realizationRect`'s reach), whose views
    /// today's list recycles: they come back with no title to change from. Once per clip and layout.
    func pruneShownTitles(_ list: SidebarListView) {
        guard !titles.shown.isEmpty, let clip = list.enclosingScrollView?.contentView.bounds, clip != titles.prunedFor else { return }
        titles.prunedFor = clip
        let reach = clip.insetBy(dx: 0, dy: -SidebarStyle.overscan)
        list.withRowGeometry {
            titles.shown = titles.shown.filter { key, _ in
                list.displayed.row(for: key).map { list.frame(for: $0).intersects(reach) } ?? false
            }
        }
    }

    /// When a title arrival on `view` ends, if one waits or runs (`startTitleArrival`): its crossfade and the loading
    /// bar's fade. Nil when none does.
    static func titleArrival(_ view: NSView, now: CFTimeInterval) -> CFTimeInterval? {
        guard let titled = view as? WorkspaceRowView,
              titled.titleArrivalPending || titled.titleArrivalScheduled || titled.titleArrivalActive else { return nil }
        let motion = Motion.sidebar
        return now + max(motion.duration(.crossfade), motion.duration(.fadeIn), motion.duration(.fadeOut))
    }
}
