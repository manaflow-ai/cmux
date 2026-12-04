import CmuxNextDaemon
import CmuxNextSidebar
import os

/// When the face rules could not read a batch: no row of it is remapped (`SidebarRowFeed` keeps each row's last
/// mapped one), and this says so.
private let faceLog = Logger(subsystem: "com.cmuxterm.app.next", category: "sidebar.face")

/// The rows of one `sections` call (or one `faceRows`) as a ``SidebarRowBatch``: each row stages into the
/// `SidebarFaceBatch` buffers (the window's, reused), one Rust call answers every face, each row finishes from its own.
final class SidebarFaceRowBatch: SidebarRowBatch {
    private let mapping: SidebarMapping
    let options: SidebarMapping.FaceOptions
    private var requests: [SidebarMapping.FaceRowRequest] = []
    private var icons: [HarnessIconLookup] = []
    private var replies: [(face: SidebarFace, tabs: [TabModel], listTitles: [String])] = []
    /// The buffers between `begin` and `run`: the options' (made with the mapping's home), unless another batch
    /// holds them (a row mapped while another batch stages); else a batch of its own.
    private var faces: SidebarFaceBatch?

    init(mapping: SidebarMapping, options: SidebarMapping.FaceOptions) {
        self.mapping = mapping
        self.options = options
    }

    func begin() {
        requests.removeAll(keepingCapacity: true)
        icons.removeAll(keepingCapacity: true)
        replies.removeAll(keepingCapacity: true)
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
        requests.append(request)
        self.icons.append(icons)
        return requests.count - 1
    }

    func run() -> Bool {
        guard let faces else { return false }
        defer {
            faces.inUse = false
            self.faces = nil
        }
        let count = faces.count
        guard let decoded = faces.run().map({ reply in (0 ..< count).map { reply.face($0, tabCount: faces.tabRange($0).count) } }) else {
            faceLog.error("sidebar face rules could not read a batch of \(count, privacy: .public) rows; their rows keep their last mapping")
            return false
        }
        replies = decoded.enumerated().map { index, face in
            let range = faces.tabRange(index)
            return (face, Array(faces.tabs[range]), Array(faces.listTitles[range]))
        }
        return true
    }

    /// The row in `slot`, from the batch's reply.
    func finish(_ slot: Int) -> SidebarWorkspace {
        guard requests.indices.contains(slot) else { return SidebarWorkspace(id: SidebarWorkspaceID(""), machineID: options.machine, title: "") }
        guard replies.indices.contains(slot), icons.indices.contains(slot) else {
            return SidebarMapping.unmapped(requests[slot].workspace, machine: options.machine)
        }
        let reply = replies[slot]
        return mapping.faceRow(requests[slot], face: reply.face, tabs: reply.tabs, listTitles: reply.listTitles,
                               harnessIcons: icons[slot], options: options)
    }

    /// The row of `workspace` as a feed's make: staged into this batch, finished from its reply.
    func make(_ request: @escaping () -> SidebarMapping.FaceRowRequest) -> SidebarRowFeed.Make {
        SidebarRowFeed.Make(batch: self, stage: { self.stage(request()) }, finish: { self.finish($0) })
    }
}
