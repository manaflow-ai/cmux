#if os(iOS)
import CmuxMobileTransport
import Foundation
import Observation

/// An authenticated directory entry from the paired Mac's current Cloud registry.
public struct CloudChatMachine: Codable, Hashable, Identifiable, Sendable {
    public let machineID: String
    public let teamID: String
    public let name: String
    /// The machine's Cloud status (`running`, `paused`, ...); nil from a Mac that does not say.
    public let status: String?
    /// The machine has run at least once (false from a Mac that does not say).
    public let ran: Bool
    /// A Cloud chat can open now: the Mac holds the machine's live link. An asleep machine is
    /// listed only for the Chief's Computer card. An older Mac lists only linked machines: true.
    public let linked: Bool
    public var id: String { teamID + "\u{1}" + machineID }

    enum CodingKeys: String, CodingKey {
        case machineID = "machine_id", teamID = "team_id", name, status, ran, linked
    }

    public init(machineID: String, teamID: String, name: String, status: String? = nil, ran: Bool = false,
                linked: Bool = true) {
        self.machineID = machineID
        self.teamID = teamID
        self.name = name
        self.status = status
        self.ran = ran
        self.linked = linked
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        machineID = try container.decode(String.self, forKey: .machineID)
        teamID = try container.decode(String.self, forKey: .teamID)
        name = try container.decode(String.self, forKey: .name)
        status = try container.decodeIfPresent(String.self, forKey: .status)
        ran = try container.decodeIfPresent(Bool.self, forKey: .ran) ?? false
        linked = try container.decodeIfPresent(Bool.self, forKey: .linked) ?? true
    }
}

/// The paired Mac's `cloud-directory` reply: whether the account pays for
/// cmux Cloud, whether the Mac shows its Cloud machine's screen on phones
/// (`desktops`, the Mac's `phone.cloudDesktop`), and its machines. An older
/// Mac's reply has neither field: false.
public struct CloudDirectory: Decodable, Hashable, Sendable {
    public let paid: Bool
    public let desktops: Bool
    public let machines: [CloudChatMachine]

    /// The machines a Cloud chat can open on now; an asleep one is the Computer card's only.
    public var chatMachines: [CloudChatMachine] { machines.filter(\.linked) }

    enum CodingKeys: String, CodingKey { case paid, desktops, machines }

    public init(paid: Bool, desktops: Bool = false, machines: [CloudChatMachine]) {
        self.paid = paid
        self.desktops = desktops
        self.machines = machines
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        paid = try container.decodeIfPresent(Bool.self, forKey: .paid) ?? false
        desktops = try container.decodeIfPresent(Bool.self, forKey: .desktops) ?? false
        machines = try container.decode([CloudChatMachine].self, forKey: .machines)
    }
}

extension LiveCoordinator {
    /// Directory reads use the same authenticated pairing lifecycle as
    /// the Mac's other services. A signed-out or replaced coordinator serves nothing.
    private func cloudLink(on macID: String) async throws -> (MacSession, any MacLink) {
        guard !stopped, canLink(macID: macID) else { throw LinkError(code: "offline", message: "Connect your Mac.") }
        touch(macID)
        guard await waitUntil(within: .seconds(20), { [weak self] in
            self?.sessions[macID]?.workspaces.daemon != nil
        }), let session = sessions[macID], !stopped else {
            throw LinkError(code: "offline", message: "Couldn't connect to your Mac.")
        }
        let link = try await pairedLink(session)
        guard !stopped, sessions[macID] === session else { throw LinkError(code: "offline", message: "Connect your Mac.") }
        return (session, link)
    }

    /// The machines a Cloud chat can open on now (asleep ones are the Computer card's only).
    public func cloudMachines(on macID: String) async throws -> [CloudChatMachine] {
        try await cloudDirectory(on: macID).chatMachines
    }

    /// The paired Mac's whole Cloud directory: its machines and whether Cloud is paid.
    public func cloudDirectory(on macID: String) async throws -> CloudDirectory {
        let (session, link) = try await cloudLink(on: macID)
        let channel = try await link.openChannel(service: "cloud-directory", args: [:])
        let directory: CloudDirectory
        do {
            directory = try await CloudChatDirectory.readDirectory(channel)
        } catch {
            await channel.close(code: "eof", reason: "directory ended")
            throw error
        }
        await channel.close(code: "eof", reason: "directory read")
        guard !stopped, sessions[macID] === session, session.currentLink === link else {
            throw LinkError(code: "offline", message: "The connection to your Mac changed.")
        }
        return directory
    }

}


/// A directory is a single JSON document followed by EOF. The deadline closes
/// its channel so a disappeared Mac cannot leave a refresh suspended forever.
public enum CloudChatDirectory {

    static func read(_ channel: any LinkChannel) async throws -> [CloudChatMachine] {
        try await readDirectory(channel).chatMachines
    }

    static func readDirectory(_ channel: any LinkChannel) async throws -> CloudDirectory {
        try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: CloudDirectory.self) { group in
                group.addTask {
                    var bytes = Data()
                    while let chunk = try await channel.receive() {
                        bytes.append(chunk)
                        guard bytes.count <= 4 * 1024 * 1024 else {
                            throw LinkError(code: "directory", message: "Couldn't load Cloud machines.")
                        }
                    }
                    if let error = channel.closedBy, error.code != "eof" { throw error }
                    return try JSONDecoder().decode(CloudDirectory.self, from: bytes)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(20))
                    await channel.close(code: "timeout", reason: "directory timed out")
                    throw LinkError(code: "timeout", message: "Couldn't load Cloud machines.")
                }
                defer { group.cancelAll() }
                return try await group.next() ?? CloudDirectory(paid: false, machines: [])
            }
        } onCancel: {
            Task { await channel.close(code: "cancelled", reason: "directory cancelled") }
        }
    }
}
#endif
