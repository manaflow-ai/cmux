import CmuxNextDaemon
public import CmuxNextSidebar

/// The sections of a window's structural pass that its next pass keeps as they are.
///
/// The pass named every listed row on every run: a listing asked, a mapping closure made and the feed's row looked up
/// for each one, whatever had changed, so a chat that finished in one group paid for the rows of every group (1,500
/// in a large session, several times a second while agents work). Here each section of a machine is remembered with
/// its members, the workspace objects in order. A pass that finds the same members in a section takes its rows from
/// the feed as the feed holds them now (``SidebarRowFeed/kept(_:)``) and names none of them. In a section whose
/// members came, went or moved, each member the last pass listed (there or in another section of the machine) stands
/// as the feed holds its row (``SidebarRowFeed/standing(_:)``), and the pass names only the ones that came: a chat
/// that a finished turn moves to the top of its section names no row, in a group of 1,000 as in one of 10.
///
/// A row that a pass did not name keeps the mapping closure of the pass that named it, so nothing in that closure may
/// be one pass's own value. Every row of a machine maps through one batch (`Machine.batch`) that takes each pass's
/// options and request, so a kept row maps with what the newest pass handed, as a named one does. What the pass's row
/// source hands rows by value is named to the face buffers (`SidebarFaceBatch.rowInputs`): when it changes, every
/// section is named again. The by-value inputs of a listing rule are the feed's (`SidebarRowFeed.beginPass(inputs:)`),
/// and the feed lets no section stand when they change.
///
/// The feed owns its kept sections (`SidebarRowFeed.passState`) and drops them with its rows; the face buffers of the
/// pass only point at them (`SidebarFaceBatch.keeping`).
final class SidebarKeptSections {
    /// The feed whose rows the sections hold (it owns this).
    private weak var feed: SidebarRowFeed?
    private var machines: [MachineID: Machine] = [:]

    init(feed: SidebarRowFeed) { self.feed = feed }

    /// A section's place in its machine: a group by its id, a run of loose rows by its first member.
    private nonisolated enum Key: Hashable, Sendable {
        case group(String), loose(ObjectIdentifier)
    }

    /// A section as a pass left it: its members (listed or not), and its rows in the feed.
    private struct Section {
        var members: [WorkspaceModel]
        var rows: SidebarKeptRows
    }

    /// One machine's sections from pass to pass.
    final class Machine {
        /// Every row of the machine maps in this batch, whichever pass named it: one call a flush.
        let batch: SidebarMapping.FaceRowBatch
        fileprivate let home: String
        /// A pass asked for the machine since the store's last `beginPass`.
        fileprivate var asked = true
        private weak var feed: SidebarRowFeed?
        private var values: [AnyHashable] = []
        private var asksListings = false
        /// The last pass took the same values: its rows may stand, whole sections or one by one.
        private var stands = false
        /// The sections of the last pass, and the ones this pass named or kept.
        private var last: [Key: Section] = [:]
        private var next: [Key: Section] = [:]

        fileprivate init(feed: SidebarRowFeed?, mapping: SidebarMapping, options: SidebarMapping.FaceOptions) {
            self.feed = feed
            home = mapping.home
            batch = SidebarMapping.FaceRowBatch(mapping: mapping, options: options)
        }

        /// A pass of the machine begins. The last pass's sections may stand unless one of `values` changed: what the
        /// listing rule and the row source take by value.
        fileprivate func begin(options: SidebarMapping.FaceOptions, values: [AnyHashable], asksListings: Bool) {
            stands = values == self.values
            last = stands ? next : [:]
            next = [:]
            (self.values, self.asksListings, asked) = (values, asksListings, true)
            batch.options = options
        }

        private static func key(_ section: DaemonSidebarSection) -> Key? {
            if let group = section.group { return Key.group(group.id.rawValue) }
            return section.workspaces.first.map { Key.loose(ObjectIdentifier($0)) }
        }

        /// The rows of `section` when the last pass listed the same members there, in the same order, and the feed
        /// holds them as that pass left them. Nil: the pass names them.
        func rows(of section: DaemonSidebarSection) -> [SidebarWorkspace]? {
            guard let key = Self.key(section), let kept = last[key], kept.members.count == section.workspaces.count,
                  zip(kept.members, section.workspaces).allSatisfy({ $0 === $1 }),
                  let rows = feed?.kept(kept.rows) else { return nil }
            next[key] = kept
            return rows
        }

        /// For a section the pass does not keep whole (``rows(of:)`` answered nil): each member's row when it stands
        /// as the feed holds it, nil for a member the pass has to name (one that came, or that does not list). Nil:
        /// none stands (the pass's values changed, or the feed is gone).
        func standing(in section: DaemonSidebarSection) -> [SidebarWorkspace?]? {
            guard stands, let feed else { return nil }
            return feed.standing(section.workspaces.map { (id: SidebarWorkspaceID($0.id), owner: ObjectIdentifier($0)) })
        }

        /// Keeps `section` as the pass just listed it: `rows` as the row source or the feed gave them, each for the
        /// member of `listed` at its place.
        func keep(_ section: DaemonSidebarSection, rows: [SidebarWorkspace], listed: [WorkspaceModel]) {
            guard let key = Self.key(section) else { return }
            let listings = asksListings ? section.workspaces.map { SidebarWorkspaceID($0.id) } : []
            guard let kept = feed?.keep(rows, asked: listings, owners: listed.map { ObjectIdentifier($0) }) else { return }
            next[key] = Section(members: section.workspaces, rows: kept)
        }
    }

    /// A pass of the feed begins: a machine that no pass asked for since the last one (it left) is forgotten.
    func beginPass() {
        if machines.values.contains(where: { !$0.asked }) { machines = machines.filter { $0.value.asked } }
        for machine in machines.values { machine.asked = false }
    }

    /// The machine `id` for this pass, with the pass's `options` in its batch. `listsHome` and `asksListings` are what
    /// the listing takes by value here (`SidebarMapping.sections`' `hidesHomeWorkspace` and whether it has a `listing`).
    func begin(_ id: MachineID, mapping: SidebarMapping, options: SidebarMapping.FaceOptions, listsHome: Bool, asksListings: Bool) -> Machine {
        let machine = machines[id].flatMap { $0.home == mapping.home ? $0 : nil } ?? Machine(feed: feed, mapping: mapping, options: options)
        machines[id] = machine
        let rowInputs = options.faces?.rowInputs ?? AnyHashable(false)
        machine.begin(options: options, values: [AnyHashable(listsHome), AnyHashable(asksListings), rowInputs], asksListings: asksListings)
        return machine
    }
}

extension SidebarFaceBatch {
    /// These buffers for a pass of `feed` whose row source is the feed's own (`SidebarRowFeed.rowSource`, or one that
    /// only adds to each row's mapping, as `laneRowSource` does). With `keepsSections`, `SidebarMapping.sections`
    /// keeps the sections of that feed's last pass that stand (`SidebarKeptSections`, which the feed owns: a pass of
    /// another feed with these buffers, a conformance check's, has its own). No feed, or the switch off: nothing is
    /// kept and the pass names every row.
    public func keeping(_ feed: SidebarRowFeed?) -> SidebarFaceBatch {
        guard keepsSections, let feed else {
            kept = nil
            return self
        }
        let sections = (feed.passState as? SidebarKeptSections) ?? SidebarKeptSections(feed: feed)
        feed.passState = sections
        sections.beginPass()
        kept = sections
        return self
    }
}
