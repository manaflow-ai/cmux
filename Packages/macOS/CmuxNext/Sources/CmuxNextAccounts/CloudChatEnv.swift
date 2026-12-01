public import CmuxNextAgentPane
public import CmuxNextCloud
import CmuxNextCompat
public import Foundation
import os

private let chatEnvLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.chatEnv")

/// A Cloud chat's picked variables (the composer's Cloud options, ``AgentPaneCloudEnvVar``) on its machine.
///
/// They go the way a machine's declared secrets go (CloudHandlers+Machine `deliverSecrets`): sealed on this Mac to
/// the machine's daemon key, written by it to `~/.config/cmux/machine-secrets.env`, which `machine.env` sources for
/// the machine's shells and agents. That file holds exactly one set (`replace-machine-secrets`), so a chat's
/// variables go together with the declared secrets this Mac holds for that machine, and ``Ledger`` keeps which ones
/// chats added (names, folder and file; dependency values, which are plain and already on the platform) so a later
/// `cmux cloud deliver-secrets` delivers them again (``withChatValues(_:machine:root:)``) instead of clearing them.
/// A folder value is read from the folder's file at each delivery and never kept.
public enum CloudChatEnv {
    /// Delivers `vars` for a chat started in `cwd` (this Mac's folder) to machine `machineID`, throwing a retryable
    /// ``CloudMoveFailure`` if the user picked variables and delivery failed or was refused by the machine.
    @MainActor
    public static func deliverOrThrow(_ vars: [AgentPaneCloudEnvVar], cwd: String?, machineID: String, api: CloudDaemon, root: URL) async throws {
        guard !vars.isEmpty else { return }
        let ledgerURL = Ledger.url(root)
        let chat = await Task.detached(priority: .userInitiated) {
            Ledger.record(vars, cwd: cwd, machine: machineID, at: ledgerURL)
            return Ledger.values(machine: machineID, at: ledgerURL)
        }.value
        guard !chat.isEmpty else { return }
        let declared = await declaredValues(machineID, api: api)
        do {
            let delivered = try await api.deliverSealedSecrets(machineID, values: Ledger.merged(declared: declared, chat: chat))
            guard case .wrote = delivered else {
                chatEnvLogger.warning("deliver(\(machineID, privacy: .public)): the machine refused")
                throw CloudMoveFailure(message: deliveryFailed, sendAgain: true)
            }
        } catch let failure as CloudMoveFailure {
            throw failure
        } catch {
            chatEnvLogger.warning("deliver(\(machineID, privacy: .public)): transport failed")
            throw CloudMoveFailure(message: deliveryFailed, sendAgain: true)
        }
    }

    static let deliveryFailed = String(localized: "cloudStart.envDeliveryFailed",
                                       defaultValue: "Cloud couldn't deliver your environment variables to the machine. Retry, or start without them.", bundle: .localizedModule)

    /// Delivers `vars` for a chat started in `cwd` (this Mac's folder) to machine `machineID`, with the machine's own
    /// declared secrets. Answers the names delivered (none when it could not); never throws, never logs a value.
    @MainActor
    public static func deliver(_ vars: [AgentPaneCloudEnvVar], cwd: String?, machineID: String, api: CloudDaemon, root: URL) async -> [String] {
        guard !vars.isEmpty else { return [] }
        let ledgerURL = Ledger.url(root)
        let chat = await Task.detached(priority: .userInitiated) {
            Ledger.record(vars, cwd: cwd, machine: machineID, at: ledgerURL)
            return Ledger.values(machine: machineID, at: ledgerURL)
        }.value
        guard !chat.isEmpty else { return [] }
        // The machine's declared secrets this Mac holds, read as its own delivery does; none when the machine has not
        // applied its config yet or the index is unreadable, so the chat's variables still arrive.
        let declared = await declaredValues(machineID, api: api)
        do {
            let delivered = try await api.deliverSealedSecrets(machineID, values: Ledger.merged(declared: declared, chat: chat))
            guard case .wrote = delivered else {
                chatEnvLogger.warning("deliver(\(machineID, privacy: .public)): the machine refused")
                return []
            }
            return chat.map(\.name)
        } catch {
            chatEnvLogger.warning("deliver(\(machineID, privacy: .public)): transport failed")
            return []
        }
    }

    /// `declared` (a machine's declared secrets about to be delivered) with the variables chats added to `machine`.
    public static func withChatValues(_ declared: [(name: String, value: String)], machine: String, root: URL) async -> [(name: String, value: String)] {
        let url = Ledger.url(root)
        let chat = await Task.detached(priority: .userInitiated) { Ledger.values(machine: machine, at: url) }.value
        return Ledger.merged(declared: declared, chat: chat)
    }

    /// The values of the names machine `machineID` declares, from this Mac's Keychain (`cmux cloud secret set`), the
    /// machine's claimed repo's first, else global; empty when none can be read.
    @MainActor
    static func declaredValues(_ machineID: String, api: CloudDaemon) async -> [(name: String, value: String)] {
        let read = { (path: String) in (try? await api.readFile(machineID, path: path)).flatMap { Data(base64Encoded: $0.dataBase64) } }
        guard let declared = CloudMachineSecrets.declared(status: await read(CloudMachineConfig.statusPath)) else { return [] }
        let indexURL = BuildStatePaths.cloudSecretsIndex(environment: ProcessInfo.processInfo.environment,
                                                         home: FileManager.default.homeDirectoryForCurrentUser)
        let index = await Task.detached(priority: .userInitiated) { CloudMachineSecrets.read(indexURL.path) }.value
        guard let stored = CloudMachineSecrets.index(from: index) else { return [] }
        let repo = CloudMachineSecrets.claimedRepo(record: await read(CloudMachineBootstrap.directory + "/repo.json"))
        let (items, _) = CloudMachineSecrets.plan(declared: declared, repo: repo, index: stored)
        return (try? await KeychainSecrets().values(items)) ?? []
    }

    /// Which variables chats added to each machine (`chat-env.json` beside `secret-ledger.json`, 0600): per machine the
    /// chat's folder and each folder name with its file, and each dependency name with its plain value. Never a
    /// folder value. Blocking file work: callers run it off the main actor.
    public nonisolated enum Ledger {
        nonisolated struct Entry: Codable, Equatable, Sendable {
            var cwd: String?
            var folder: [String: String]
            var dependency: [String: String]
        }

        public static func url(_ root: URL) -> URL { root.appendingPathComponent("chat-env.json", isDirectory: false) }

        static func load(_ url: URL) -> [String: Entry] {
            guard let data = try? Data(blockingContentsOf: url) else { return [:] }
            return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
        }

        /// Replaces machine `machine`'s entry with `vars` (the latest start on it names its set).
        public static func record(_ vars: [AgentPaneCloudEnvVar], cwd: String?, machine: String, at url: URL) {
            var all = load(url)
            var entry = Entry(cwd: cwd, folder: [:], dependency: [:])
            for v in vars {
                switch v.source {
                case .folder(let file): entry.folder[v.name] = file
                case .dependency(_, let value): entry.dependency[v.name] = value
                }
            }
            all[machine] = entry
            guard let data = try? JSONEncoder().encode(all) else { return }
            try? FileManager.checked.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.blockingWrite(to: url, options: .atomic)
            try? FileManager.checked.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }

        /// Machine `machine`'s chat variables now: dependency values, then the folder's current values (the folder
        /// wins), each a name the machine takes (``CloudMachineSecrets/isName(_:)``).
        public static func values(machine: String, at url: URL) -> [(name: String, value: String)] {
            guard let entry = load(url)[machine] else { return [] }
            var vars = entry.dependency.sorted { $0.key < $1.key }.map {
                AgentPaneCloudEnvVar(name: $0.key, source: .dependency(environment: nil, value: $0.value))
            }
            vars += entry.folder.sorted { $0.key < $1.key }.map { AgentPaneCloudEnvVar(name: $0.key, source: .folder(file: $0.value)) }
            return AgentPaneCloudEnvVar.values(vars, cwd: entry.cwd).filter { CloudMachineSecrets.isName($0.name) }
        }

        /// `declared` with `chat` over it: a name the chat sets replaces the declared value (the person picked it for
        /// this chat); every other declared value stays.
        public static func merged(declared: [(name: String, value: String)], chat: [(name: String, value: String)]) -> [(name: String, value: String)] {
            let chatNames = Set(chat.map(\.name))
            return declared.filter { !chatNames.contains($0.name) } + chat
        }
    }
}
