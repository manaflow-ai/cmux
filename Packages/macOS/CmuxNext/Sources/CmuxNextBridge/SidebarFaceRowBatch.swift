import CmuxNextDaemon
import CmuxNextSidebar
import os

/// When the face rules could not read a batch: no row of it is remapped (`SidebarRowFeed` keeps each row's last
/// mapped one), and this says so.
private let faceLog = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.face")

/// The rows of one `sections` call (or one `faceRows`) as a ``SidebarRowBatch``: each row stages into the
/// `SidebarFaceBatch` buffers (the window's, reused), one Rust call answers every face, each row finishes from its own.
/// A row whose stage read nothing that changed since its last map (only what its finish reads did: a lane's state,
/// a page's favicon) comes back from its ``Staged`` facts (`restage`): no stage, no encoding, no rules call for it.
final class SidebarFaceRowBatch: SidebarRowBatch {
    /// One row between its stage and its finish: what `row` takes, the harness icons it staged with, and the face
    /// the rules answered for it (nil until the batch ran). The feed keeps it for the row's next map.
    struct Staged {
        var request: SidebarMapping.FaceRowRequest
        var icons: HarnessIconLookup
        var reply: (face: SidebarFace, tabs: [TabModel], listTitles: [String])?
    }

    private let mapping: SidebarMapping
    let options: SidebarMapping.FaceOptions
    /// The rows of the batch by slot, staged or added again from their kept facts.
    private var rows: [Staged] = []
    /// The slots of the staged rows, in the order the rules answer them.
    private var stagedSlots: [Int] = []
    /// The buffers between `begin` and `run`: the options' (made with the mapping's home), unless another batch
    /// holds them (a row mapped while another batch stages); else a batch of its own.
    private var faces: SidebarFaceBatch?

    init(mapping: SidebarMapping, options: SidebarMapping.FaceOptions) {
        self.mapping = mapping
        self.options = options
    }

    func begin() {
        rows.removeAll(keepingCapacity: true)
        stagedSlots.removeAll(keepingCapacity: true)
        let batch = options.faces.flatMap { $0.inUse || !$0.home.elementsEqual(mapping.home.utf8) ? nil : $0 }
            ?? SidebarFaceBatch(home: mapping.home)
        batch.inUse = true
        batch.reset(showsUnread: options.showsUnread, newTabTitled: !options.newTabTitle.isEmpty)
        faces = batch
    }

    /// Adds `request`'s row and returns its slot.
    func stage(_ request: SidebarMapping.FaceRowRequest) -> Int {
        let icons = options.harnessIcons(), workspace = request.workspace, newTabPages = request.newTabPages
        let newTabTitle = options.newTabTitle, tabTitle = options.tabTitle
        faces?.append(workspace, local: options.machine == .local, status: request.status, selectedTab: options.selectedTab,
                      focusedPane: options.focusedPane(workspace),
                      newTabPages: newTabPages,
                      listTitle: { SidebarMapping.listTitle($0, of: workspace, newTabPages: newTabPages, newTabTitle: newTabTitle, tabTitle: tabTitle) },
                      branded: { $0.agentBrand != nil || icons.custom(for: $0.agentSession?.harness) != nil })
        stagedSlots.append(rows.count)
        rows.append(Staged(request: request, icons: icons))
        return rows.count - 1
    }

    /// Adds a row again from its kept facts (``facts(_:)`` of an earlier batch) and returns its slot; nil for facts
    /// this batch did not make.
    func restage(_ facts: Any) -> Int? {
        guard let facts = facts as? Staged, facts.reply != nil else { return nil }
        rows.append(facts)
        return rows.count - 1
    }

    /// The facts of slot `slot` once the batch ran, for the row's next map; nil before.
    func facts(_ slot: Int) -> Any? {
        rows.indices.contains(slot) && rows[slot].reply != nil ? rows[slot] : nil
    }

    func run() -> Bool {
        guard let faces else { return false }
        defer {
            faces.inUse = false
            self.faces = nil
        }
        // Every row came back from its kept facts: nothing to ask the rules.
        guard !stagedSlots.isEmpty else { return true }
        let count = faces.count
        guard count == stagedSlots.count,
              let decoded = faces.run().map({ reply in (0 ..< count).map { reply.face($0, tabCount: faces.tabRange($0).count) } }) else {
            faceLog.error("sidebar face rules could not read a batch of \(count, privacy: .public) rows; their rows keep their last mapping")
            return false
        }
        for (index, face) in decoded.enumerated() {
            let range = faces.tabRange(index)
            rows[stagedSlots[index]].reply = (face, Array(faces.tabs[range]), Array(faces.listTitles[range]))
        }
        return true
    }

    /// The row in `slot`, from the batch's reply.
    func finish(_ slot: Int) -> SidebarWorkspace {
        guard rows.indices.contains(slot) else { return SidebarWorkspace(id: SidebarWorkspaceID(""), machineID: options.machine, title: "") }
        let row = rows[slot]
        guard let reply = row.reply else { return SidebarMapping.unmapped(row.request.workspace, machine: options.machine) }
        return mapping.faceRow(row.request, face: reply.face, tabs: reply.tabs, listTitles: reply.listTitles,
                               harnessIcons: row.icons, options: options)
    }

    /// The row of `workspace` as a feed's make: staged into this batch, finished from its reply.
    func make(_ request: @escaping () -> SidebarMapping.FaceRowRequest) -> SidebarRowFeed.Make {
        SidebarRowFeed.Make(batch: self, stage: { self.stage(request()) }, finish: { self.finish($0) },
                            staged: { self.facts($0) }, restage: { self.restage($0) })
    }
}
