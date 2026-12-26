import CmuxNextAgentPane
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextRemote
import Foundation
public import Observation

/// A machine's gauges as Classic samples them (`GET /api/vm/{id}/stats`).
public nonisolated struct ClassicCloudStats: Decodable, Equatable, Sendable {
    public var state: String?
    public var cpus, cpuPercent, memoryTotalMb, memoryUsedMb, diskTotalMb, diskUsedMb: Double?
}

/// What the pane's Ports and Resources tabs show of one connected machine, read when they are looked at.
@MainActor
@Observable
public final class ClassicCloudMachineInspection {
    /// Where a reading stands; a failed one says so in the tab.
    nonisolated enum Phase: Equatable, Sendable { case idle, reading, read, failed }

    private(set) var ports: [Int] = []
    private(set) var portsPhase = Phase.idle
    private(set) var stats: ClassicCloudStats?
    private(set) var statsPhase = Phase.idle
    @ObservationIgnored private let machineID: String
    @ObservationIgnored private let vms: CloudClassicVMs
    @ObservationIgnored private let daemon: DaemonService
    @ObservationIgnored private let link: ClassicCloudMachineLink

    init(machineID: String, vms: CloudClassicVMs, daemon: DaemonService, link: ClassicCloudMachineLink) {
        (self.machineID, self.vms, self.daemon, self.link) = (machineID, vms, daemon, link)
    }

    /// Reads what listens on the machine, over this Mac's own link to it.
    func readPorts() async {
        guard portsPhase != .reading else { return }
        portsPhase = .reading
        do {
            guard let connection = daemon.connection else { throw ClassicCloudController.gone }
            let table = try await connection.request(MachineListeningTCPRequest()).stdout
            let found = Self.ports(in: table)
            if ports != found { ports = found }
            portsPhase = .read
        } catch {
            daemon.logger.error("classic port scan failed: \(String(describing: error), privacy: .public)")
            portsPhase = .failed
        }
    }

    func readStats() async {
        guard statsPhase != .reading else { return }
        statsPhase = .reading
        do {
            stats = try await vms.stats(machineID)
            statsPhase = .read
        } catch {
            daemon.logger.error("classic stats failed: \(String(describing: error), privacy: .public)")
            statsPhase = .failed
        }
    }

    /// The link ended: what listened then says nothing about the next connection.
    func forget() {
        ports = []
        (portsPhase, statsPhase) = (.idle, .idle)
    }

    /// The machine's `port` on this Mac, through its link: `http://127.0.0.1:<local>/`.
    func forward(_ port: Int) async throws -> URL {
        guard let admin = await link.linkAdmin() else { throw ClassicCloudController.gone }
        switch await admin.portForward(port: port, workspaceRoot: "/") {
        case .success(let forward):
            guard let url = URL(string: forward.url) else { throw ClassicCloudController.gone }
            return url
        case .failure(let reason):
            throw AgentPaneCloudMachines.ClassicRefusal(code: "cloud.classic.port", message: reason ?? ClassicCloudStrings.portFailed(port))
        }
    }

    /// The local socket of the machine's session, for a full client in a terminal.
    func clientSocket() async throws -> String { try await link.socketPath() }

    /// SSH, the machine's own services and its desktop are not a person's ports.
    nonisolated static let internalPorts: Set<Int> = Set([22, 1337, 7777, 8080] + Array(5901...5916) + Array(6901...6916))
    nonisolated static let desktopPort = 6901

    /// The ports of an `ss -H -ltn` table a forward reaches: those bound to every address or to 127.0.0.1, ascending.
    nonisolated static func ports(in table: String) -> [Int] {
        var found = Set<Int>()
        for line in table.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.contains("LISTEN"), let local = fields.first(where: { $0.contains(":") }), let colon = local.lastIndex(of: ":"),
                  let port = Int(local[local.index(after: colon)...]), !internalPorts.contains(port) else { continue }
            let address = local[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: "%").first.map(String.init) ?? ""
            if ["0.0.0.0", "*", "::", "::ffff:0.0.0.0", "127.0.0.1", "::ffff:127.0.0.1", "::1", "localhost"].contains(address) { found.insert(port) }
        }
        return found.sorted()
    }
}
