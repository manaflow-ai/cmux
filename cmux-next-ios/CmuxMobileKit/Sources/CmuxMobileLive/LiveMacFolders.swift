#if os(iOS)
import CmuxMobileModel
import CmuxMobileTransport
import Foundation

/// A Mac's folders over its hostd `folders` service (PROTOCOL.md `folders`): one channel per op,
/// opened behind `auth`, one JSON frame back, then `eof`. The Mac decides what it lists (its switch,
/// this iPhone's grant there, its privacy limits); this side only carries the person's answer.
extension LiveCoordinator {
    /// The longest a folder op waits for the Mac.
    nonisolated static let folderDeadline: Duration = .seconds(20)

    /// One `folders` op on `macID`, its frame decoded as `T`.
    func folders<T: Decodable & Sendable>(_ args: [String: String], on macID: String, as: T.Type) async throws -> T {
        let name = store.teams.lazy.flatMap(\.macs).first { $0.id == macID }?.name ?? String(localized: "mobile.live.yourMac", defaultValue: "your Mac", bundle: .module)
        guard !stopped, canLink(macID: macID) else {
            throw MacFolderError(code: "offline", message: String(localized: "mobile.live.folders.connectFirst", defaultValue: "Connect to \(name) to see its folders.", bundle: .module))
        }
        touch(macID)
        guard await waitUntil(within: .seconds(20), { [weak self] in self?.sessions[macID]?.servedLink != nil }),
              let session = sessions[macID], !stopped else {
            throw MacFolderError(code: "offline", message: String(localized: "mobile.live.folders.cantConnect", defaultValue: "Can't connect to \(name). Make sure it's awake and cmux is open.", bundle: .module))
        }
        let link = try await pairedLink(session)
        let channel = try await link.openChannel(service: "folders", args: args)
        let data: Data
        do {
            data = try await Self.readFrame(channel, macName: name)
        } catch {
            await channel.close(code: "eof", reason: "folders ended")
            throw error
        }
        await channel.close(code: "eof", reason: "folders read")
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw MacFolderError(code: "protocol", message: String(localized: "mobile.live.folders.unreadable", defaultValue: "Couldn't read the folders \(name) sent.", bundle: .module))
        }
    }

    /// The channel's one frame, or the Mac's refusal in the person's words; bounded in time and size.
    nonisolated static func readFrame(_ channel: any LinkChannel, macName: String) async throws -> Data {
        try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                var bytes = Data()
                while let chunk = try await channel.receive() {
                    bytes.append(chunk)
                    guard bytes.count <= 8 << 20 else {
                        throw MacFolderError(code: "too_large", message: String(localized: "mobile.live.folders.tooLarge", defaultValue: "This folder is too large to list.", bundle: .module))
                    }
                }
                if let closed = channel.closedBy, closed.code != "eof" {
                    throw MacFolderError.from(code: closed.code, reason: closed.message, macName: macName)
                }
                return bytes
            }
            group.addTask {
                try await Task.sleep(for: folderDeadline)
                await channel.close(code: "timeout", reason: "folders timed out")
                throw MacFolderError(code: "timeout", message: String(localized: "mobile.live.folders.unreachable", defaultValue: "Can't reach \(macName) right now. Make sure it's awake and cmux is open.", bundle: .module))
            }
            defer { group.cancelAll() }
            return try await group.next() ?? Data()
        }
    }
}

extension MultiMacWorkspaceBackend: MacFolderBackend {
    public func folderSupport(on macID: String) -> MacFolderSupport {
        MacFolderSupport(capabilities: coordinator?.store.macCapabilities[macID])
    }

    public func folderStatus(on macID: String) async throws -> MacFolderStatus {
        try await requireCoordinator().folders(["op": "status"], on: macID, as: MacFolderStatus.self)
    }

    public func grantFolders(on macID: String, trigger: MacFolderGrantTrigger) async throws -> MacFolderStatus {
        // The name the Mac already lists this iPhone by (its pairing's device name).
        let coordinator = try requireCoordinator()
        return try await coordinator.folders(["op": "grant", "trigger": trigger.rawValue, "name": coordinator.deviceName], on: macID,
                                             as: MacFolderStatus.self)
    }

    public func revokeFolders(on macID: String) async throws {
        _ = try await requireCoordinator().folders(["op": "revoke"], on: macID, as: MacFolderStatus.self)
    }

    public func listFolder(_ path: String, hidden: Bool, on macID: String) async throws -> MacFolderListing {
        try await requireCoordinator().folders(["op": "list", "path": path, "hidden": hidden ? "1" : "0"], on: macID,
                                               as: MacFolderListing.self)
    }

    private func requireCoordinator() throws -> LiveCoordinator {
        guard let coordinator else { throw MacFolderError(code: "offline", message: String(localized: "mobile.live.folders.noMac", defaultValue: "Not connected to a Mac.", bundle: .module)) }
        return coordinator
    }
}
#endif
