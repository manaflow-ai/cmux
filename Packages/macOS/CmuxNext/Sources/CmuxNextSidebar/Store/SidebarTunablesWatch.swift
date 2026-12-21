import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation

/// The sidebar tunables workspace rows draw from (agent mark, presence dots,
/// row badge, stack size, the row name),
/// observed once for every row. Each `WorkspaceRowView.configure` used to arm
/// its own observation, so every status tick left one more registration
/// behind; now a change redraws the live rows from one registration.
@MainActor
final class SidebarTunablesWatch {
    static let shared = SidebarTunablesWatch()

    typealias Values = (agentMark: SidebarAgentMarkVariant, presenceDots: Bool, driveIndicator: SidebarDriveIndicatorVariant, rowBadge: SidebarRowBadgeStyle, stackCap: SidebarRowBadgeStackCap, busyUnreadMark: SidebarBusyUnreadMark, workspaceTitleMotion: SidebarWorkspaceTitleMotionVariant,
                         rowTitle: SidebarRowTitleMode, rowTitleSingleChat: Bool, agentSignature: Bool, agentBadges: AgentBadgesExperiment)

    /// Every tunable a listed row draws or lays out from, read together so one pass can tell whether any changed.
    private struct Snapshot: Equatable {
        var agentMark: SidebarAgentMarkVariant, presenceDots: Bool, driveIndicator: SidebarDriveIndicatorVariant, rowBadge: SidebarRowBadgeStyle, stackCap: SidebarRowBadgeStackCap
        var busyUnreadMark: SidebarBusyUnreadMark
        var workspaceTitleMotion: SidebarWorkspaceTitleMotionVariant
        var rowTitle: SidebarRowTitleMode, rowTitleSingleChat: Bool
        /// `appearance.agentSignature` (DesignSettings): the rows' dot glyphs.
        var agentSignature: Bool
        /// Laid out, not configured: the hover close's spot and glyph size.
        var rowCloseSpot: SidebarRowCloseSpot
        /// `experiments.agentBadges` (Settings > Advanced > Experiments): a row's status pill and running beam.
        var agentBadges: AgentBadgesExperiment
        /// `sidebar.metalList`: the lists draw their rows with Metal (`SidebarMetalList.sync`).
        var metalList: Bool

        static func read() -> Snapshot {
            Snapshot(agentMark: SidebarTunables.agentMark.value, presenceDots: SidebarTunables.presenceDots.value,
                     driveIndicator: SidebarTunables.driveIndicator.value,
                     rowBadge: SidebarRowBadgeStyle.tunable.value, stackCap: SidebarRowBadgeStackCap.tunable.value,
                     busyUnreadMark: SidebarBusyUnreadMark.tunable.value,
                     workspaceTitleMotion: SidebarTunables.workspaceTitleMotion.value,
                     rowTitle: SidebarTunables.rowTitle.value, rowTitleSingleChat: SidebarTunables.rowTitleSingleChat.value,
                     agentSignature: DesignSettings.shared.agentSignature,
                     rowCloseSpot: SidebarTunables.rowCloseSpot.value,
                     agentBadges: DesignSettings.shared.agentBadges, metalList: SidebarTunables.metalList.value)
        }

        var values: Values {
            (agentMark, presenceDots, driveIndicator, rowBadge, stackCap, busyUnreadMark, workspaceTitleMotion, rowTitle, rowTitleSingleChat, agentSignature, agentBadges)
        }
    }

    private let rows = NSHashTable<WorkspaceRowView>.weakObjects()
    /// The lists that follow `sidebar.metalList` and draw their rows again with Metal when a value here changes.
    let metalLists = NSHashTable<SidebarListView>.weakObjects()
    /// Lists that draw with Metal whatever the switch says (the list bench's own list, `debug.list_bench {renderer}`).
    let metalForced = NSHashTable<SidebarListView>.weakObjects()
    /// The values the live rows drew with; nil until a row first asks.
    private var snapshot: Snapshot?
    /// The one registration of the values: armed again by the read after it fired. While the hop of a change was a flag
    /// reset, two hops of one registration (a write can call a plain tracking's `onChange` twice, ``CancellableTracking``)
    /// each armed one, and each of those two more at the next such write.
    private var tracking: CancellableTracking.Held?

    /// The current values; `row` is redrawn when one changes.
    func values(for row: WorkspaceRowView) -> Values {
        rows.add(row)
        return current().values
    }

    /// Redraws the live rows when a tunable they read differs from what they drew with. The observation runs this
    /// one main-actor hop after a change; a test that sets a tunable and draws a row in the same turn calls it right
    /// after the set. A pass that finds nothing new returns without touching a row: one set used to run three full
    /// passes over every live row in the process (two observations and the test's own call), which stalled
    /// whole-process test runs on the main thread until the watchdog killed them.
    func changed() {
        guard let drawn = snapshot else { return } // no row has drawn yet
        let now = refresh()
        guard now != drawn else { return }
        for list in metalLists.allObjects {
            SidebarMetalList.sync(list)
            list.metal?.lookChanged()
        }
        for row in rows.allObjects {
            row.redrawLastConfiguration()
            // `sidebar.rowCloseSpot` changes no configuration: lay the controls out again (the close re-renders its glyph).
            row.needsLayout = true
            row.closeSlot.made?.needsLayout = true
        }
    }

    private func current() -> Snapshot {
        snapshot ?? refresh()
    }

    /// Reads the values into `snapshot`, registering the one observation when none is pending.
    private func refresh() -> Snapshot {
        let now: Snapshot
        if let tracking, !tracking.registration.isEnded {
            now = Snapshot.read()
        } else {
            let tracked = CancellableTracking.track {
                Snapshot.read()
            } onChange: {
                Task { @MainActor in SidebarTunablesWatch.shared.changed() }
            }
            now = tracked.value
            tracking = tracked.registration.held
        }
        snapshot = now
        return now
    }
}
