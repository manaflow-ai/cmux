import CmuxMobileAgentChat
import CmuxMobileChief
import Foundation

/// One peer entry returned by acpmux `_acpmux/status` (`peers[]`).
public struct AcpmuxPeerStatus: Hashable, Sendable {
    public var name: String
    public var transport: String?
    public var connected: Bool
    public var cloudRegistryID: String?
    public var state: String?
    public var health: AgentMachineResources?

    public init(
        name: String,
        transport: String? = nil,
        connected: Bool = true,
        cloudRegistryID: String? = nil,
        state: String? = nil,
        health: AgentMachineResources? = nil
    ) {
        self.name = name
        self.transport = transport
        self.connected = connected
        self.cloudRegistryID = cloudRegistryID
        self.state = state
        self.health = health
    }

    public init?(json: JSONValue) {
        guard let name = json["name"]?.stringValue.flatMap({ trimmedNonEmpty($0) }) else { return nil }
        let transport = json["transport"]?.stringValue.flatMap(trimmedNonEmpty)
        let connected = json["connected"] == .bool(true)
        let cloudRegistryID = json["cloudRegistryId"]?.stringValue.flatMap(trimmedNonEmpty)
        let state = json["state"]?.stringValue.flatMap(trimmedNonEmpty)
        let health = json["health"].flatMap(AgentMachineResources.init(healthJSON:))
        self.init(
            name: name,
            transport: transport,
            connected: connected,
            cloudRegistryID: cloudRegistryID,
            state: state,
            health: health
        )
    }
}

/// Parsed `_acpmux/status` reply (`{device, peers}`).
public struct AcpmuxStatusReply: Hashable, Sendable {
    public var device: String?
    public var peers: [String: AcpmuxPeerStatus]

    public init(device: String? = nil, peers: [String: AcpmuxPeerStatus] = [:]) {
        self.device = device
        self.peers = peers
    }

    public init(json: JSONValue) {
        let device = json["device"]?.stringValue.flatMap(trimmedNonEmpty)
        var parsed: [String: AcpmuxPeerStatus] = [:]
        for item in json["peers"]?.arrayValue ?? [] {
            if let peer = AcpmuxPeerStatus(json: item) {
                parsed[peer.name] = peer
            }
        }
        self.init(device: device, peers: parsed)
    }

    func peer(named name: String) -> AcpmuxPeerStatus? {
        if let exact = peers[name] { return exact }
        let target = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else { return nil }
        return peers.values.first { $0.name.caseInsensitiveCompare(target) == .orderedSame }
    }
}

extension CloudMachine {
    /// Converts `CmuxMobileChief.CloudMachine` into the composer machine chip/card info model.
    public func agentCloudMachineInfo(teamID: String? = nil) -> AgentCloudMachineInfo {
        let mappedStatus: AgentCloudMachineStatus = switch status {
        case .provisioning: .provisioning
        case .starting: .starting
        case .running: .running
        case .pausing: .pausing
        case .paused: .paused
        case .deleting: .deleting
        case .failed: .failed
        }
        let spec: AgentCloudMachineSpec? = {
            guard let cpu = size.cpu, let mem = size.memoryMB, let disk = size.diskMB else {
                if size.cpu != nil || size.memoryMB != nil || size.diskMB != nil {
                    return AgentCloudMachineSpec(cpu: size.cpu ?? 0, memoryMB: size.memoryMB ?? 0, diskMB: size.diskMB ?? 0)
                }
                return nil
            }
            return AgentCloudMachineSpec(cpu: cpu, memoryMB: mem, diskMB: disk)
        }()
        return AgentCloudMachineInfo(
            id: id,
            teamID: teamID,
            name: name ?? "",
            status: mappedStatus,
            size: spec,
            error: error,
            pauseReason: pauseReason,
            pausedBySpendCap: pausedBySpendCap
        )
    }
}

extension CloudChatMachine {
    public func agentCloudMachineInfo() -> AgentCloudMachineInfo {
        let mappedStatus: AgentCloudMachineStatus = switch status?.lowercased() {
        case "provisioning": .provisioning
        case "starting", "waking", "resuming": .starting
        case "pausing": .pausing
        case "paused", "asleep": .paused
        case "deleting": .deleting
        case "failed", "error": .failed
        default: linked ? .running : .paused
        }
        return AgentCloudMachineInfo(
            id: machineID,
            teamID: teamID.isEmpty ? nil : teamID,
            name: name,
            status: mappedStatus
        )
    }
}

/// Resolves a Cloud machine matching an acpmux peer (by exact registry ID, then unique case-insensitive name).
public func matchedCloudMachine(
    from machines: [AgentCloudMachineInfo],
    cloudID: String?,
    peerName: String?
) -> AgentCloudMachineInfo? {
    if let cloudID = trimmedNonEmpty(cloudID),
       let exact = machines.first(where: { $0.id == cloudID || $0.id.caseInsensitiveCompare(cloudID) == .orderedSame }) {
        return exact
    }
    guard let needle = trimmedNonEmpty(peerName) else { return nil }
    let idMatches = machines.filter { $0.id.caseInsensitiveCompare(needle) == .orderedSame }
    if idMatches.count == 1 { return idMatches[0] }
    let nameMatches = machines.filter { trimmedNonEmpty($0.name)?.caseInsensitiveCompare(needle) == .orderedSame }
    return nameMatches.count == 1 ? nameMatches[0] : nil
}

/// Derives `AgentChatMachineState` from acpmux session row, attach detail, `_acpmux/status` peer health,
/// Cloud machine inventory, and hub readiness.
func resolveAcpmuxMachineState(
    session: AcpmuxSession?,
    attachDetail: JSONValue?,
    summary: AgentSessionSummary,
    cloudContext: AgentCloudMachineInfo?,
    statusReply: AcpmuxStatusReply,
    cloudMachines: [AgentCloudMachineInfo],
    isOffline: Bool
) -> AgentChatMachineState? {
    if let cloudContext {
        let freshCloud = matchedCloudMachine(from: cloudMachines, cloudID: cloudContext.id, peerName: cloudContext.name)
            ?? cloudContext
        let peerHealth = statusReply.peer(named: freshCloud.name)?.health
            ?? statusReply.peer(named: freshCloud.id)?.health
        let chipState: MachineChipState = if isOffline && freshCloud.status == .running {
            .reconnecting
        } else {
            .ready
        }
        return AgentChatMachineState(
            kind: .cloud,
            id: freshCloud.id,
            name: freshCloud.name,
            localName: nil,
            connected: !isOffline && freshCloud.status == .running,
            chipState: chipState,
            cloudMachine: freshCloud,
            resources: freshCloud.status == .running ? peerHealth : nil
        )
    }

    let peerName = session?.peer ?? attachDetail?["peer"]?.stringValue.flatMap(trimmedNonEmpty)
    let hostKind = session?.hostKind ?? attachDetail?["hostKind"]?.stringValue.flatMap(trimmedNonEmpty)
    let sessionHost = session?.host ?? attachDetail?["host"]?.stringValue.flatMap(trimmedNonEmpty)

    if let peerName {
        let peerStatus = statusReply.peer(named: peerName)
        let matchedCloud = matchedCloudMachine(
            from: cloudMachines,
            cloudID: peerStatus?.cloudRegistryID,
            peerName: peerName
        )
        let isCloud = matchedCloud != nil
            || peerStatus?.cloudRegistryID != nil
            || hostKind == "cloud"
            || summary.machine?.kind == .cloud
        let kind: AgentChatMachineKind = isCloud ? .cloud : .ssh
        let peerConnected = !isOffline && (peerStatus?.connected ?? (summary.status != .disconnected))
        let baseChipState: MachineChipState = {
            if let peerStage = peerStatus?.state?.lowercased() {
                switch peerStage {
                case "paused", "pausing", "asleep": return .paused
                case "starting", "provisioning", "waking", "resuming": return .waking
                case "failed", "error": return isCloud ? .machineFailed : .reconnecting
                default: break
                }
            }
            if !peerConnected { return .reconnecting }
            return .ready
        }()
        let suppressResources = baseChipState.isAsleepOrDown
            || (matchedCloud?.status == .paused || matchedCloud?.status == .pausing || matchedCloud?.status == .failed || matchedCloud?.status == .deleting)
        return AgentChatMachineState(
            kind: kind,
            id: matchedCloud?.id ?? peerStatus?.cloudRegistryID ?? peerName,
            name: matchedCloud?.name ?? sessionHost ?? peerName,
            localName: statusReply.device ?? (summary.macName.isEmpty ? nil : summary.macName),
            connected: peerConnected,
            chipState: baseChipState,
            cloudMachine: matchedCloud,
            resources: suppressResources ? nil : peerStatus?.health
        )
    }

    let macName = sessionHost ?? statusReply.device ?? trimmedNonEmpty(summary.macName)
    guard let macName else { return summary.machine }
    let kind: AgentChatMachineKind = hostKind == "cloud" ? .cloud : (hostKind == "ssh" ? .ssh : .local)
    let localConnected = !isOffline && summary.status != .disconnected
    return AgentChatMachineState(
        kind: kind,
        id: nil,
        name: macName,
        localName: statusReply.device ?? trimmedNonEmpty(summary.macName),
        connected: localConnected,
        chipState: localConnected ? .ready : .reconnecting,
        cloudMachine: nil,
        resources: nil
    )
}

private func trimmedNonEmpty(_ value: String?) -> String? {
    guard let value else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}
