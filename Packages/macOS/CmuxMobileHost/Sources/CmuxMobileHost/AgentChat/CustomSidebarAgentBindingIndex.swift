public import Foundation
public import CmuxAgentChat

/// Indexes the registry's most-recent-first records once per sidebar snapshot.
public struct CustomSidebarAgentBindingIndex {
    private static let limit = 24
    private let records: [AgentChatSessionRecord]
    private var byPanel: [UUID: [Int]] = [:]
    private var unboundByWorkspace: [String: [Int]] = [:]

    public init(records: [AgentChatSessionRecord]) {
        self.records = records
        for (index, record) in records.enumerated() {
            if let panelId = record.surfaceID.flatMap(UUID.init(uuidString:)) {
                if byPanel[panelId, default: []].count < Self.limit {
                    byPanel[panelId, default: []].append(index)
                }
            } else if let workspaceId = record.workspaceID,
                      unboundByWorkspace[workspaceId, default: []].count < Self.limit {
                unboundByWorkspace[workspaceId, default: []].append(index)
            }
        }
    }

    public func bindings(workspaceId: UUID, panelIds: Set<UUID>) -> [(AgentChatSessionRecord, UUID?)] {
        var indices = unboundByWorkspace[workspaceId.uuidString] ?? []
        for panelId in panelIds {
            indices.append(contentsOf: byPanel[panelId] ?? [])
        }
        return indices.sorted().prefix(Self.limit).map { index in
            let record = records[index]
            return (record, record.surfaceID.flatMap(UUID.init(uuidString:)))
        }
    }
}
