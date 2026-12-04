import CmuxNextCompat
public import CmuxNextDaemon
public import CmuxNextSidebar
import CmuxNextWakeups
import Observation

/// Read by a tile's mapping under its observation; writing it fires (and so removes) that observation.
@Observable
fileprivate final class SidebarTileCancel {
    var epoch: UInt64 = 0
}

/// The band's items that name an open workspace (a pinned workspace's tile, a top row), each mapped under its own
/// observation, as the list's rows are (`SidebarRowFeed`). The band's pass read every tile's workspace inside its one
/// observation, so a change in any pinned workspace (a terminal's title, an agent's step) mapped every tile again,
/// with the rest of the pass (live session: 129 main-thread samples in 10 s, 1.8 s of stalls over 33 ms).
///
/// The pass reads which workspaces the band names (``placed(in:resolve:)``, in its observation) and asks
/// ``infos(_:inputs:map:)`` for their items outside it: a tile mapped before whose reads did not change keeps its item;
/// a new or changed tile maps now, under its own observation. A change a tile read calls ``onStale`` once on the next
/// turn of the main queue (however many tiles changed), and the owner runs its pass again: only those tiles map.
/// Each tile has one armed observation at most: a tile mapped again or dropped fires its old one through its cancel
/// signal (the registrar drops it), and its generation makes that callback a no-op.
@MainActor
public final class SidebarTileFeed {
    /// A band item that names an open workspace, and that workspace's machine.
    public nonisolated struct Placed: Sendable {
        public let ref: LayoutItemRef
        public let workspace: WorkspaceModel
        public let machine: MachineID

        public init(ref: LayoutItemRef, workspace: WorkspaceModel, machine: MachineID) {
            self.ref = ref
            self.workspace = workspace
            self.machine = machine
        }
    }

    private final class Tile {
        weak var workspace: WorkspaceModel?
        let machine: MachineID
        var info: SidebarItemInfo?
        /// Its observation is armed: nothing it read changed since it mapped.
        var armed = false
        /// The armed observation's generation; a callback of an older one is stale.
        var generation: UInt64 = 0
        let cancel = SidebarTileCancel()
        let tracking = SingleArmedTracking()

        init(workspace: WorkspaceModel, machine: MachineID) {
            self.workspace = workspace
            self.machine = machine
        }
    }

    private var tiles: [LayoutItemRef: Tile] = [:]
    /// The by-value inputs every tile mapped with (whether workspaces auto-name, the language): a change maps every tile again.
    private var inputs: AnyHashable?
    private var staleScheduled = false
    /// Runs once on the main queue's next turn after one or more tiles' reads changed: the owner runs its pass again.
    private let onStale: @MainActor () -> Void

    /// `onStale`: the owner's pass, run again once after tiles changed (its new run asks ``infos(_:inputs:map:)``).
    public init(onStale: @escaping @MainActor () -> Void) {
        self.onStale = onStale
    }

    /// The items of `layout` that name an open workspace (`resolve`; nil: closed or another device's), each ref once, in
    /// layout order. Reads the layout and what `resolve` reads, no workspace's content: call it in the pass's observation.
    public static func placed(in layout: SidebarLayoutDocument,
                              resolve: (LayoutItemRef) -> (workspace: WorkspaceModel, machine: MachineID)?) -> [Placed] {
        var seen = Set<LayoutItemRef>()
        return layout.sections.flatMap(\.items).compactMap { item in
            guard item.ref.kind == LayoutItemRef.workspaceKind, seen.insert(item.ref).inserted,
                  let (workspace, machine) = resolve(item.ref) else { return nil }
            return Placed(ref: item.ref, workspace: workspace, machine: machine)
        }
    }

    /// The item of each of `placed` by its ref: as last mapped while nothing it read changed, else mapped now by `map`
    /// under the tile's own observation. A tile no longer placed is forgotten. `inputs`: what `map` takes by value; when
    /// they change every tile maps again. Call it outside any observation tracking (a tracking around it would take
    /// each mapped tile's reads too).
    public func infos(_ placed: [Placed], inputs: AnyHashable,
                      map: (WorkspaceModel, MachineID) -> SidebarItemInfo) -> [LayoutItemRef: SidebarItemInfo] {
        if inputs != self.inputs {
            for tile in tiles.values { disarm(tile) }
            tiles.removeAll()
            self.inputs = inputs
        }
        var infos: [LayoutItemRef: SidebarItemInfo] = [:]
        for item in placed where infos[item.ref] == nil {
            var tile = tiles[item.ref]
            if let known = tile, known.workspace !== item.workspace || known.machine != item.machine {
                disarm(known)
                tile = nil
            }
            let current = tile ?? Tile(workspace: item.workspace, machine: item.machine)
            tiles[item.ref] = current
            if let info = current.info, current.armed {
                infos[item.ref] = info
                continue
            }
            let info = arm(current, ref: item.ref, workspace: item.workspace, map: map)
            current.info = info
            infos[item.ref] = info
        }
        if tiles.count != infos.count {
            for (ref, tile) in tiles where infos[ref] == nil {
                disarm(tile)
                tiles[ref] = nil
            }
        }
        return infos
    }

    /// ``infos(_:inputs:map:)`` with each tile mapped as the band maps a workspace (`SidebarMapping.tileInfos`): `pageFace`
    /// the list rows' face, `faces` the window's face buffers, `homeShellTitle` what an unnamed home shell reads (it takes
    /// `inputs` by value: whether workspaces auto-name). A tile the face rules could not read draws its name alone.
    public func infos(_ placed: [Placed], inputs: AnyHashable, pageFace: @escaping (WorkspaceModel, TabModel, TabModel?) -> SidebarMapping.PageFace,
                      faces: SidebarFaceBatch?, homeShellTitle: (MachineID) -> String?) -> [LayoutItemRef: SidebarItemInfo] {
        infos(placed, inputs: inputs) { workspace, machine in
            SidebarMapping.shared.tileInfos([(workspace, machine)], pageFace: pageFace, homeShellTitle: homeShellTitle, faces: faces).first
                ?? SidebarItemInfo(workspaceRow: SidebarMapping.unmapped(workspace, machine: machine), color: nil)
        }
    }

    /// Maps `tile` under an observation that marks it stale on its next change (one armed at most).
    private func arm(_ tile: Tile, ref: LayoutItemRef, workspace: WorkspaceModel,
                     map: (WorkspaceModel, MachineID) -> SidebarItemInfo) -> SidebarItemInfo {
        disarm(tile)
        tile.armed = true
        let generation = tile.generation, cancel = tile.cancel, machine = tile.machine
        return tile.tracking.track(shape: []) {
            _ = cancel.epoch
            return map(workspace, machine)
        } onChange: { [weak self] in
            MainDelivery().run { self?.markStale(ref, generation: generation) }
        }
    }

    /// Removes `tile`'s armed observation: the write fires it (the registrar drops it) and the new generation makes its
    /// callback a no-op.
    private func disarm(_ tile: Tile) {
        tile.generation &+= 1
        guard tile.armed else { return }
        tile.armed = false
        tile.cancel.epoch &+= 1
    }

    /// Runs inside the mutation that fired the tile's observation (before the new value is stored): it only marks the
    /// tile and leaves the pass for the main queue's next turn, once for every tile that changed until then.
    private func markStale(_ ref: LayoutItemRef, generation: UInt64) {
        guard let tile = tiles[ref], tile.generation == generation, tile.armed else { return }
        tile.armed = false
        guard !staleScheduled else { return }
        staleScheduled = true
        MainDelivery().later { [weak self] in
            guard let self else { return }
            staleScheduled = false
            onStale()
        }
    }
}
