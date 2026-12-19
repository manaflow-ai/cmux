public import CmuxNextAgentActivity
public import CmuxNextApps
import Foundation

extension AgentTreeAppOps {
    /// Read both watches together. Sorting and linking run off the main actor.
    @MainActor public static func sidebarTree(
        lanes: AgentLaneStore = .shared,
        chiefLanes: AgentLaneStore = .chief
    ) -> AgentTreeAppOps {
        AgentTreeAppOps {
            let (local, chief) = await MainActor.run { (lanes.lanes, chiefLanes.lanes) }
            return await AgentLaneStore.agentTreeSnapshot(lanes: local, chiefLanes: chief)
        }
    }
}

/// An ambiguous name, participant or coordinator key cannot identify a parent.
private nonisolated struct TreeIndex {
    private var values: [String: Set<String>] = [:]

    mutating func add(_ key: String?, id: String) {
        if let key { values[key, default: []].insert(id) }
    }

    subscript(key: String?) -> String? {
        guard let key, let ids = values[key], ids.count == 1 else { return nil }
        return ids.first
    }
}

extension AgentLaneStore {
    /// Each mirrored session appears once. Only a valid Chief home ID becomes a root.
    @concurrent public nonisolated static func agentTreeSnapshot(
        lanes: [String: AgentActivityLane], chiefLanes: [String: AgentActivityLane]
    ) async -> AgentTreeSnapshot {
        let all = lanes.merging(chiefLanes) { _, chief in chief }
        let ordered = all.values.sorted { $0.id < $1.id }
        var names: [String?: TreeIndex] = [:]
        var owners = TreeIndex()
        var participants = TreeIndex()
        var turns: [String: [AgentActivityLane]] = [:]
        var roots = Set<String>()
        var parents: [String: String] = [:]
        var kinds: [String: String] = [:]

        for lane in ordered {
            names[lane.peer, default: TreeIndex()].add(lane.name, id: lane.id)
            guard let root = chiefRoot(lane.chiefID) else { continue }
            roots.insert(root)
            parents[lane.id] = root
            if lane.chiefRole == "compactor" {
                kinds[lane.id] = "compactor"
            } else if lane.chiefRole == "turn" || lane.chiefChildren != nil {
                kinds[lane.id] = "turn"
                turns[root, default: []].append(lane)
                owners.add(lane.chiefChildren, id: root)
                participants.add(lane.chiefParticipant, id: root)
            }
        }

        for lane in ordered where parents[lane.id] == nil {
            func resolve(_ key: String?) -> String? {
                guard let key else { return nil }
                let direct = all[key].flatMap { $0.peer == lane.peer ? $0.id : nil }
                guard let id = direct ?? names[lane.peer]?[key], id != lane.id else { return nil }
                return id
            }
            // Preserve direct nesting under a worker. A coordinator tag can
            // identify a Chief even after its last turn has disappeared.
            let direct = resolve(lane.sessionParent) ?? resolve(lane.spawnedBy)
            if let parent = direct, kinds[parent] != "turn" {
                parents[lane.id] = parent
            } else if let root = ownerRoot(lane.parent) ?? owners[lane.parent] {
                roots.insert(root)
                parents[lane.id] = root
            } else {
                parents[lane.id] = direct ?? resolve(lane.parent) ?? participants[lane.chiefOwner]
            }
        }
        removeCycles(&parents, ordered: ordered)
        let chiefs = roots.sorted().map { id in
            AgentTreeNode(id: id, kind: "chief", state: treeChiefState(turns[id] ?? []))
        }
        let nodes = ordered.map { lane in
            let parent = parents[lane.id]
            let kind = kinds[lane.id] ?? (parent == nil ? "agent" : "subagent")
            return AgentTreeNode(id: lane.id, kind: kind, parentID: parent, state: lane.state.rawValue,
                                 slot: kind == "compactor" ? lane.chiefSlot : nil)
        }
        return AgentTreeSnapshot(chiefs: chiefs, nodes: nodes)
    }

    private nonisolated static func chiefRoot(_ home: String?) -> String? {
        guard let home, home.utf8.count == 8,
              home.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        return "chief:" + home
    }

    private nonisolated static func ownerRoot(_ parent: String?) -> String? {
        let prefix = "optchat-chief:"
        guard let parent, parent.hasPrefix(prefix) else { return nil }
        return chiefRoot(String(parent.dropFirst(prefix.count)))
    }

    /// Match the sidebar: a waiting or running turn wins, otherwise only the newest turn counts.
    private nonisolated static func treeChiefState(_ turns: [AgentActivityLane]) -> String {
        if turns.contains(where: { $0.state == .input }) { return "input" }
        if turns.contains(where: { $0.state == .working }) { return "working" }
        let newest = turns.max { ($0.turnNumber ?? -1) < ($1.turnNumber ?? -1) }
        return newest?.state.rawValue ?? "idle"
    }

    /// Each node has at most one parent. Visit each edge once, cutting a back edge
    /// deterministically so even malformed tags cannot produce a recursive tree.
    private nonisolated static func removeCycles(_ parents: inout [String: String], ordered: [AgentActivityLane]) {
        var visited = Set<String>()
        for lane in ordered where !visited.contains(lane.id) {
            var path = Set<String>()
            var id = lane.id
            while let next = parents[id], !visited.contains(id) {
                path.insert(id)
                if path.contains(next) {
                    parents[id] = nil
                    break
                }
                id = next
            }
            visited.formUnion(path)
        }
    }
}
