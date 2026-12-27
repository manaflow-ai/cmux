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

/// What the pane's Ports, Displays and Resources tabs show of one connected machine, read when they are looked at.
@MainActor
@Observable
public final class ClassicCloudMachineInspection {
    /// Where a reading stands; a failed one says so in the tab.
    nonisolated enum Phase: Equatable, Sendable { case idle, reading, read, failed }

    private(set) var ports: [Int] = []
    /// The loopback address each listed port answers on.
    @ObservationIgnored private var hosts: [Int: String] = [:]
    private(set) var portsPhase = Phase.idle
    /// The machine's desktops, by number (1 is its own).
    private(set) var displays: [Int] = []
    private(set) var displaysPhase = Phase.idle
    private(set) var isStartingDisplay = false
    /// The press of New Display that has no answer yet: pressing again asks for the same display, never a second one.
    @ObservationIgnored private var displayRequest: String?
    private(set) var stats: ClassicCloudStats?
    private(set) var statsPhase = Phase.idle
    /// The gauges as last told, and what they tell of.
    @ObservationIgnored private var told: (stats: ClassicCloudStats?, size: ClassicCloudMachineDetails.Shape?, gauges: [ClassicCloudDetailsView.Content.Gauge])?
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
            hosts = Self.hosts(in: table)
            let found = hosts.keys.sorted()
            if ports != found { ports = found }
            portsPhase = .read
        } catch {
            daemon.logger.error("classic port scan failed: \(String(describing: error), privacy: .public)")
            portsPhase = .failed
        }
    }

    /// The machine's gauges, worded again only when a reading or the machine's size changed.
    func gauges(size: ClassicCloudMachineDetails.Shape?) -> [ClassicCloudDetailsView.Content.Gauge] {
        let stats = stats
        if let told, told.stats == stats, told.size == size { return told.gauges }
        let gauges = ClassicCloudController.gauges(stats, size: size)
        told = (stats, size, gauges)
        return gauges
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

    /// Reads the machine's displays from classic's helper on it, never from what listens: the helper keeps a spare desktop
    /// running for the next New Display, which is no display yet.
    func readDisplays() async {
        guard displaysPhase != .reading else { return }
        displaysPhase = .reading
        do {
            displays = try await vms.displays(machineID).sorted()
            displaysPhase = .read
        } catch {
            daemon.logger.error("classic display list failed: \(String(describing: error), privacy: .public)")
            displaysPhase = .failed
        }
    }

    /// Starts another display on the machine; its number, or nil while one is already starting.
    func startDisplay() async throws -> Int? {
        guard !isStartingDisplay else { return nil }
        isStartingDisplay = true
        defer { isStartingDisplay = false }
        let request = displayRequest ?? UUID().uuidString.lowercased()
        displayRequest = request
        let number = try await vms.newDisplay(machineID, request: request)
        displayRequest = nil
        if !displays.contains(number) { displays = (displays + [number]).sorted() }
        return number
    }

    /// The link ended: what listened then says nothing about the next connection.
    func forget() {
        (ports, displays, hosts) = ([], [], [:])
        (portsPhase, displaysPhase, statsPhase) = (.idle, .idle, .idle)
    }

    /// The machine's `port` on this Mac, through its link: `http://127.0.0.1:<local>/`.
    func forward(_ port: Int) async throws -> URL {
        guard let admin = await link.linkAdmin() else { throw ClassicCloudController.gone }
        switch await admin.portForward(port: port, host: hosts[port], workspaceRoot: "/") {
        case .success(let forward):
            guard let url = URL(string: forward.url) else { throw ClassicCloudController.gone }
            return url
        case .failure(let reason):
            daemon.logger.error("classic port \(port) not forwarded: \(reason ?? "no answer", privacy: .private)")
            throw AgentPaneCloudMachines.ClassicRefusal(code: "cloud.classic.port", message: ClassicCloudStrings.portFailed(port))
        }
    }

    /// The local socket of the machine's session, for a full client in a terminal.
    func clientSocket() async throws -> String { try await link.socketPath() }

    /// SSH, the machine's own services and its desktop are not a person's ports.
    nonisolated static let internalPorts: Set<Int> = Set([22, 1337, 7777, 8080] + Array(5901...5916) + Array(6901...6916))
    nonisolated static let desktopPort = 6901

    /// The port display `number` serves its page on.
    nonisolated static func port(ofDisplay number: Int) -> Int { desktopPort - 1 + number }

    /// The ports of an `ss -H -ltnp` table a forward reaches, ascending (``hosts(in:)``).
    nonisolated static func ports(in table: String) -> [Int] { hosts(in: table).keys.sorted() }

    /// Those ports, bound to every address or to a loopback one, each with the address to forward to: `::1` for a service
    /// that listens nowhere else. The container runtime's own port, a new number each boot, is known by its owner; a port
    /// with no named owner is listed.
    nonisolated static func hosts(in table: String) -> [Int: String] {
        var found: [Int: String] = [:]
        for line in table.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.contains("LISTEN"), let local = fields.first(where: { $0.contains(":") }), let colon = local.lastIndex(of: ":"),
                  let port = Int(local[local.index(after: colon)...]), !internalPorts.contains(port),
                  !isContainerRuntime(line) else { continue }
            let address = local[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: "%").first.map(String.init) ?? ""
            if ["0.0.0.0", "*", "::", "::ffff:0.0.0.0", "127.0.0.1", "::ffff:127.0.0.1", "localhost"].contains(address) {
                found[port] = "127.0.0.1"
            } else if address == "::1", found[port] == nil {
                found[port] = "::1"
            }
        }
        return found
    }

    /// Whether only containerd or dockerd holds `line`'s socket: `users:(("containerd",pid=1,fd=2))`, or netstat's `1/containerd`.
    private nonisolated static func isContainerRuntime(_ line: Substring) -> Bool {
        var owners: [Substring] = []
        if let users = line.range(of: "users:((") {
            owners = line[users.upperBound...].split(separator: "(").compactMap { $0.split(separator: "\"").first }
        } else if let last = line.split(whereSeparator: \.isWhitespace).last, let slash = last.firstIndex(of: "/"), Int(last[..<slash]) != nil {
            owners = [last[last.index(after: slash)...]]
        }
        return !owners.isEmpty && owners.allSatisfy { ["containerd", "dockerd"].contains($0) }
    }
}
