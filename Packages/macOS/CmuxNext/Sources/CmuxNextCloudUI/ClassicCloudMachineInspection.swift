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
    private(set) var portsPhase = Phase.idle
    /// The machine's desktops that serve now, by number (1 is its own).
    private(set) var displays: [Int] = []
    private(set) var isStartingDisplay = false
    /// The press of New Display that has no answer yet: pressing again asks for the same display, never a second one.
    @ObservationIgnored private var displayRequest: String?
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
            let found = Self.ports(in: table), serving = Self.displays(in: table)
            if ports != found { ports = found }
            if displays != serving { displays = serving }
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
        (ports, displays) = ([], [])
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

    /// The port display `number` serves its page on.
    nonisolated static func port(ofDisplay number: Int) -> Int { desktopPort - 1 + number }

    /// The displays an `ss -H -ltnp` table shows serving, by number.
    nonisolated static func displays(in table: String) -> [Int] {
        listening(in: table).filter { (desktopPort...6916).contains($0) }.map { $0 - desktopPort + 1 }.sorted()
    }

    /// The ports of an `ss -H -ltnp` table a forward reaches: those bound to every address or to 127.0.0.1, ascending. The
    /// container runtime's own port, a new number each boot, is known by its owner; a port with no named owner is listed.
    nonisolated static func ports(in table: String) -> [Int] { listening(in: table).subtracting(internalPorts).sorted() }

    private nonisolated static func listening(in table: String) -> Set<Int> {
        var found = Set<Int>()
        for line in table.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.contains("LISTEN"), let local = fields.first(where: { $0.contains(":") }), let colon = local.lastIndex(of: ":"),
                  let port = Int(local[local.index(after: colon)...]), !isContainerRuntime(line) else { continue }
            let address = local[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: "%").first.map(String.init) ?? ""
            if ["0.0.0.0", "*", "::", "::ffff:0.0.0.0", "127.0.0.1", "::ffff:127.0.0.1", "::1", "localhost"].contains(address) { found.insert(port) }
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
