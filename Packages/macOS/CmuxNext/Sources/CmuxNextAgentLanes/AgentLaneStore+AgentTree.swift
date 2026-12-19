public import CmuxNextAgentActivity
public import CmuxNextApps
import Foundation

/// The app-provider projection of ACPmux's structural lanes. This stays in
/// the lane target so the provider can read both the normal and Chief stores
/// without making the generic app-ops target depend on UI state.
extension AgentTreeAppOps {
    /// `agent_tree.list` over the lane stores the Mac app already mirrors.
    @MainActor public static func sidebarTree(
        lanes: AgentLaneStore = .shared,
        chiefLanes: AgentLaneStore = .chief
    ) -> AgentTreeAppOps {
        AgentTreeAppOps { AgentLaneStore.agentTreeSnapshot(lanes: lanes, chiefLanes: chiefLanes) }
    }
}

extension AgentLaneStore {
    /// Builds a structural tree without copying prompts, paths, titles or
    /// latest messages. Chief sessions come from the Chief watch and ordinary
    /// lanes from the app watch; duplicate IDs are kept once.
    @MainActor public static func agentTreeSnapshot(
        lanes: AgentLaneStore = .shared,
        chiefLanes: AgentLaneStore = .chief
    ) -> AgentTreeSnapshot {
        var all: [String: AgentActivityLane] = chiefLanes.lanes
        for (id, lane) in lanes.lanes where all[id] == nil { all[id] = lane }

        let chiefs = Dictionary(grouping: all.values.compactMap { lane -> (String, AgentActivityLane)? in
            guard let chiefID = lane.chiefID else { return nil }
            return (chiefID, lane)
        }, by: { $0.0 }).mapValues { $0.map { $0.1 } }

        let chiefIDs = chiefs.keys.sorted()
        let rootID = { (chiefID: String) in "chief:\(chiefID)" }
        let chiefParentKeys = Dictionary(uniqueKeysWithValues: chiefIDs.map { id in
            (id, "optchat-chief:\(id)")
        })

        var idByName: [String: String] = [:]
        for (id, lane) in all { idByName[lane.name] = id }

        func stateRank(_ state: AgentActivityLane.State) -> Int {
            switch state {
            case .input: 4
            case .working: 3
            case .failed: 2
            case .lost: 1
            case .idle: 0
            }
        }

        func chiefState(_ values: [AgentActivityLane]) -> String {
            let turns = values.filter { $0.chiefRole == "turn" }
            let source = turns.isEmpty ? values : turns
            return source.max { stateRank($0.state) < stateRank($1.state) }?.state.rawValue ?? "idle"
        }

        func chiefFor(_ lane: AgentActivityLane) -> String? {
            if let chiefID = lane.chiefID { return chiefID }
            guard let parent = lane.parent else { return nil }
            return chiefParentKeys.first(where: { $0.value == parent })?.key
        }

        /// Parent tags are opaque topology identifiers. Drop path-shaped or
        /// control-bearing values rather than turning this read scope into a
        /// path disclosure channel.
        func structuralKey(_ raw: String) -> String? {
            guard raw.utf8.count <= 256, !raw.contains("/"), !raw.contains("\\"),
                  !raw.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7f }) else { return nil }
            return raw
        }

        func parentID(for lane: AgentActivityLane) -> (id: String?, key: String?) {
            let raw = lane.parent ?? lane.spawnedBy
            guard let raw, !raw.isEmpty else { return (nil, nil) }
            let key = structuralKey(raw)
            if let direct = all[raw] { return (direct.id, key) }
            if let direct = idByName[raw] { return (direct, key) }
            if let chiefID = chiefParentKeys.first(where: { $0.value == raw })?.key { return (rootID(chiefID), key) }
            return (nil, key)
        }

        func kind(for lane: AgentActivityLane) -> String {
            if lane.chiefRole == "compactor" { return "compactor" }
            if lane.chiefRole == "turn" { return "turn" }
            let bareName = lane.name.split(separator: "/").last.map(String.init) ?? lane.name
            if bareName.hasPrefix("optchat-sub-") || chiefFor(lane) != nil { return "subagent" }
            return "agent"
        }

        let roots = chiefIDs.map { id -> AgentTreeChief in
            let values = chiefs[id] ?? []
            let participant = values.compactMap(\.chiefParticipant).first
            return AgentTreeChief(id: rootID(id), participant: participant, state: chiefState(values))
        }
        let primary = roots.first

        var nodes: [AgentTreeNode] = []
        nodes.reserveCapacity(all.count)
        for lane in all.values.sorted(by: { $0.id < $1.id }) {
            let kind = kind(for: lane)
            let parent = if let chiefID = lane.chiefID, lane.chiefRole != nil {
                (rootID(chiefID), chiefParentKeys[chiefID])
            } else {
                parentID(for: lane)
            }
            nodes.append(AgentTreeNode(id: lane.id, kind: kind, parentID: parent.id, parentKey: parent.key,
                                       state: lane.state.rawValue, harness: lane.harness))
        }

        let slots = nodes.filter { $0.kind == "compactor" }
            .sorted { $0.id < $1.id }
        return AgentTreeSnapshot(chief: primary, nodes: nodes, compaction: AgentTreeCompaction(slots: slots))
    }
}
