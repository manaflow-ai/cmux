public import CmuxNextAgentPane
public import CmuxNextCloud
import CmuxNextCompat
import Darwin
public import Foundation
import os

nonisolated private let chatEnvLogger = Logger(subsystem: "com.cmuxterm.app.next", category: "cloud.chatEnv")

/// A Cloud chat's picked variables (the composer's Cloud options, ``AgentPaneCloudEnvVar``) on its machine, in two
/// ways (``plan(_:cwd:)``):
///
/// - A folder value whose name looks like a credential (``AgentPaneCloudFolderEnv/looksSecret(_:)``) is a secret: it
///   never reaches the machine. It goes into the vault pinned to its hosts (``CloudChatSecrets``, cmux-platform
///   `/v1/machines/{id}/chat-secrets`), the machine's network adds it to requests toward them, and the machine gets a
///   placeholder (`cmux-secret://NAME`). One with no known host, or a value that can't be a header, isn't sent: the
///   start is refused naming it, so the person turns it off rather than it landing on the machine.
/// - A plain folder value, a dependency environment's plain variable and each secret's placeholder go the way a
///   machine's declared secrets go (CloudHandlers+Machine `deliverSecrets`): sealed on this Mac to the machine's daemon
///   key and written to `~/.config/cmux/machine-secrets.env`, which `machine.env` sources for its shells and agents.
///   That file holds exactly one set (`replace-machine-secrets`), so they go together with the declared secrets this
///   Mac holds for the machine, and ``Ledger`` keeps which ones chats added (plain folder names and file, dependency
///   values, placeholders; never a secret's value) so a later `cmux cloud deliver-secrets` delivers them again
///   (``withChatValues(_:machine:root:)``) instead of clearing them.
///
/// Any failure is thrown as a retryable ``CloudMoveFailure`` naming variables, never values: the start's card shows it.
public struct CloudChatEnv {
    public init() {}
    /// How a start's variables go: plain values as variables, secrets through the vault, and the names that can't go.
    public struct Plan: Sendable {
        public var plain: [(name: String, value: String)] = []
        public var secrets: [CloudChatSecrets.Secret] = []
        /// Secrets with no host to pin them to, or a value no header can carry: never sent.
        public var unsendable: [String] = []
        /// The folder names that are secrets (kept out of the ledger's plain names).
        public var secretNames: Set<String> = []
        /// Each secret's file in the chat's folder, so a later start on the machine can read it again.
        public var secretFiles: [String: String] = [:]
    }

    /// The largest secret value a header carries (the platform's limit).
    nonisolated static let maxSecretBytes = 16 * 1024

    /// `vars` for a chat in `cwd`, the folder's values read now. Blocking file work: callers run it off the main actor.
    public nonisolated static func plan(_ vars: [AgentPaneCloudEnvVar], cwd: String?) -> Plan {
        var plan = Plan()
        let files = Dictionary(vars.compactMap { v -> (String, String)? in if case .folder(let file) = v.source { return (v.name, file) }; return nil },
                               uniquingKeysWith: { _, last in last })
        let folderNames = Set(files.keys)
        for (name, value) in AgentPaneCloudEnvVar.values(vars, cwd: cwd) {
            guard folderNames.contains(name), AgentPaneCloudFolderEnv.looksSecret(name) else {
                plan.plain.append((name, value))
                continue
            }
            plan.secretNames.insert(name)
            plan.secretFiles[name] = files[name]
            let hosts = AgentPaneCloudFolderEnv.hosts(for: name)
            if hosts.isEmpty || !headerValue(value) { plan.unsendable.append(name) } else {
                plan.secrets.append(.init(name: name, value: value, hosts: hosts))
            }
        }
        return plan
    }

    /// The secrets earlier starts on the machine routed (`entry`), read again from their folders, but for the names in
    /// `except` (the start's own). A platform call names a machine's whole set, so these go with the start's own or
    /// they'd be revoked under the chats that use them; one whose file no longer has it can't go and is dropped.
    nonisolated static func carried(_ entry: Ledger.Entry?, except: Set<String>) -> (secrets: [CloudChatSecrets.Secret], from: [String: Ledger.Source]) {
        var secrets: [CloudChatSecrets.Secret] = [], from: [String: Ledger.Source] = [:]
        for (name, source) in (entry?.routedFrom ?? [:]).sorted(by: { $0.key < $1.key }) where !except.contains(name) {
            let hosts = AgentPaneCloudFolderEnv.hosts(for: name)
            guard let value = AgentPaneCloudEnvVar.values([.init(name: name, source: .folder(file: source.file))], cwd: source.cwd).first?.value,
                  !hosts.isEmpty, headerValue(value) else { continue }
            secrets.append(.init(name: name, value: value, hosts: hosts))
            from[name] = source
        }
        return (secrets, from)
    }

    /// Whether `value` can stand in an HTTP header (printable ASCII or tab, 1 to 16 KiB).
    nonisolated static func headerValue(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= maxSecretBytes && value.utf8.allSatisfy { $0 == 9 || (0x20...0x7e).contains($0) }
    }

    /// Delivers `vars` for a chat started in `cwd` (this Mac's folder) to machine `machineID`: secrets through
    /// `grant` (``CloudCLICall/chatSecrets(machine:secrets:signedIn:socket:)``), the rest sealed with the machine's own
    /// declared secrets. Answers the names delivered; throws a retryable ``CloudMoveFailure`` naming what didn't go.
    @MainActor
    public static func deliver(_ vars: [AgentPaneCloudEnvVar], cwd: String?, machineID: String, api: CloudDaemon, root: URL,
                               grant: @MainActor ([CloudChatSecrets.Secret]) async -> CloudChatSecrets.Outcome) async throws -> [String] {
        // A start that picked none leaves what an earlier chat on the machine set, as it always has.
        guard !vars.isEmpty else { return [] }
        let ledgerURL = Ledger.url(root)
        let (plan, earlier, carried) = await Task.detached(priority: .userInitiated) {
            let plan = Self.plan(vars, cwd: cwd), earlier = Ledger.load(ledgerURL)[machineID]
            return (plan, earlier, Self.carried(earlier, except: plan.secretNames.union(plan.plain.map(\.name))))
        }.value
        if !plan.unsendable.isEmpty { throw failure(Strings.noHost(plan.unsendable), code: "cloud.chat_env.no_host") }
        // Earlier chats' secrets on the machine stay: a start with none of its own doesn't touch the vault, and one with
        // its own sends them with every earlier one it can read again (the platform's set is the machine's whole set).
        var routed = (earlier?.routed ?? [:]).filter { name, _ in !plan.secretNames.contains(name) && !plan.plain.contains { $0.name == name } }
        var routedFrom = (earlier?.routedFrom ?? [:]).filter { name, _ in routed[name] != nil }
        if !plan.secrets.isEmpty {
            let sent = plan.secrets + carried.secrets
            switch await grant(sent) {
            case .granted(let env, _):
                routed = env.filter { name, _ in sent.contains { $0.name == name } }
                routedFrom = carried.from
                for secret in plan.secrets { routedFrom[secret.name] = .init(cwd: cwd, file: plan.secretFiles[secret.name] ?? ".env") }
                routedFrom = routedFrom.filter { name, _ in routed[name] != nil }
            case .refused(let code, _):
                chatEnvLogger.warning("deliver(\(machineID, privacy: .public)): secrets refused \(code, privacy: .public)")
                let names = plan.secrets.map(\.name)
                throw failure(code == CloudChatSecrets.unavailableCode ? Strings.vaultOff(names) : Strings.failed, code: "cloud.chat_env.secrets")
            }
        }
        let chat = await Task.detached(priority: .userInitiated) { [routed, routedFrom] in
            Ledger.record(vars, cwd: cwd, secrets: plan.secretNames, routed: routed, routedFrom: routedFrom, machine: machineID, at: ledgerURL)
            return Ledger.values(machine: machineID, at: ledgerURL)
        }.value
        let delivered = plan.plain.map(\.name) + plan.secrets.map(\.name)
        guard !chat.isEmpty else { return delivered }
        // The machine's declared secrets this Mac holds, read as its own delivery does; none when the machine has not
        // applied its config yet or the index is unreadable, so the chat's variables still arrive.
        let declared = await declaredValues(machineID, api: api)
        let sealed: CloudDaemon.SealedDelivery
        do {
            sealed = try await api.deliverSealedSecrets(machineID, values: Ledger.merged(declared: declared, chat: chat))
        } catch {
            chatEnvLogger.warning("deliver(\(machineID, privacy: .public)): transport failed")
            throw failure(Strings.failed, code: "cloud.chat_env.delivery")
        }
        guard case .wrote = sealed else {
            chatEnvLogger.warning("deliver(\(machineID, privacy: .public)): the machine refused")
            throw failure(Strings.failed, code: "cloud.chat_env.delivery")
        }
        return delivered
    }

    /// ``deliver(_:cwd:machineID:api:root:grant:)`` with secrets set by the bundled `cmux` (`cli`) as the signed-in person
    /// of `auth`, through this Mac's daemon at `socket()`.
    @MainActor
    public static func deliver(_ vars: [AgentPaneCloudEnvVar], cwd: String?, machineID: String, api: CloudDaemon, root: URL, cli: CloudCLICall,
                               auth: CloudAuth, socket: @MainActor () async -> String?) async throws -> [String] {
        try await deliver(vars, cwd: cwd, machineID: machineID, api: api, root: root) { secrets in
            await cli.chatSecrets(machine: machineID, secrets: secrets, signedIn: auth, socket: await socket())
        }
    }

    static func failure(_ message: String, code: String) -> CloudMoveFailure {
        CloudMoveFailure(message: message, code: code, sendAgain: true)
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
        let indexURL = BuildStatePaths.cloudSecretsIndex(environment: ProcessInfo.processInfo.environment,
                                                         home: FileManager.default.homeDirectoryForCurrentUser)
        // task-owner: cancelled immediately on early return if status or local index is absent so a stalled repo.json never delays delivery.
        let repoTask = Task.detached(priority: .userInitiated) {
            (try? await api.readFile(machineID, path: CloudMachineBootstrap.directory + "/repo.json"))
                .flatMap { Data(base64Encoded: $0.dataBase64) }
        }
        async let statusData = (try? await api.readFile(machineID, path: CloudMachineConfig.statusPath)).flatMap { Data(base64Encoded: $0.dataBase64) }
        async let indexText = Task.detached(priority: .userInitiated) { CloudMachineSecrets.read(indexURL.path) }.value
        guard let declared = CloudMachineSecrets.declared(status: await statusData),
              let stored = CloudMachineSecrets.index(from: await indexText) else {
            repoTask.cancel()
            return []
        }
        let repo = CloudMachineSecrets.claimedRepo(record: await repoTask.value)
        let (items, _) = CloudMachineSecrets.plan(declared: declared, repo: repo, index: stored)
        return (try? await KeychainSecrets().values(items)) ?? []
    }

    /// The start card's text: names only, never a value.
    enum Strings {
        static func noHost(_ names: [String]) -> String {
            String(localized: "cloudStart.chatEnv.noHost", defaultValue: "\(names.joined(separator: ", ")) looks like a secret with no known host, so Cloud won't send it. Turn it off in Cloud options and send again.", bundle: .localizedModule)
        }

        static func vaultOff(_ names: [String]) -> String {
            String(localized: "cloudStart.chatEnv.vaultOff", defaultValue: "Cloud can't keep \(names.joined(separator: ", ")) off the machine yet, so nothing was sent. Turn it off in Cloud options and send again.", bundle: .localizedModule)
        }

        static var failed: String {
            // retry-prompt-ok: Retry runs the whole start again, a new billed machine when this start made its own (the
            // failure deleted it), so it is the person's call
            String(localized: "cloudStart.envDeliveryFailed", defaultValue: "Cloud couldn't deliver your environment variables to the machine. Retry, or start without them.", bundle: .localizedModule)
        }
    }

    /// Which variables chats added to each machine (`chat-env.json` beside `secret-ledger.json`, 0600): per machine the
    /// chat's folder and each plain folder name with its file, each dependency name with its plain value, and each
    /// secret's placeholder. Never a folder value, and never a secret's name as a folder name. Blocking file work:
    /// callers run it off the main actor.
    public nonisolated struct Ledger {
        public nonisolated init() {}
        nonisolated struct Entry: Codable, Equatable, Sendable {
            var cwd: String?
            var folder: [String: String]
            var dependency: [String: String]
            /// Each secret's placeholder (`cmux-secret://NAME`); absent in a ledger written before secrets went
            /// through the vault.
            var routed: [String: String]?
            /// Where each routed secret is read again (its chat's folder and file), never its value.
            var routedFrom: [String: Source]?
        }

        /// A routed secret's folder and file.
        public nonisolated struct Source: Codable, Equatable, Sendable {
            public var cwd: String?
            public var file: String
            public init(cwd: String?, file: String) { self.cwd = cwd; self.file = file }
        }

        public static func url(_ root: URL) -> URL { root.appendingPathComponent("chat-env.json", isDirectory: false) }

        static func load(_ url: URL) -> [String: Entry] {
            guard let data = try? Data(blockingContentsOf: url) else { return [:] }
            return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
        }

        /// Replaces machine `machine`'s entry with `vars` (the latest start on it names its set): folder names in
        /// `secrets` are left out (their placeholders are `routed`, every chat's on the machine, read again from
        /// `routedFrom`).
        public static func record(_ vars: [AgentPaneCloudEnvVar], cwd: String?, secrets: Set<String> = [], routed: [String: String] = [:],
                                  routedFrom: [String: Source] = [:], machine: String, at url: URL) {
            var all = load(url)
            var entry = Entry(cwd: cwd, folder: [:], dependency: [:], routed: routed.isEmpty ? nil : routed,
                              routedFrom: routedFrom.isEmpty ? nil : routedFrom)
            for v in vars {
                switch v.source {
                case .folder(let file): if !secrets.contains(v.name) { entry.folder[v.name] = file }
                case .dependency(_, let value): entry.dependency[v.name] = value
                }
            }
            all[machine] = entry
            let data: Data
            do {
                data = try JSONEncoder().encode(all)
            } catch {
                chatEnvLogger.error("record(\(machine, privacy: .public)): failed to encode ledger (\(String(describing: type(of: error)), privacy: .public))")
                return
            }
            let dir = url.deletingLastPathComponent()
            let staged = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
            do {
                try FileManager.checked.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try? FileManager.checked.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
                try data.blockingWrite(to: staged, options: .withoutOverwriting)
            } catch {
                let nsError = error as NSError
                chatEnvLogger.error("record(\(machine, privacy: .public)): failed to stage ledger (\(nsError.domain, privacy: .public):\(nsError.code, privacy: .public))")
                return
            }
            do {
                try FileManager.checked.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staged.path)
                if Darwin.rename(staged.path, url.path) != 0 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
            } catch {
                let nsError = error as NSError
                chatEnvLogger.warning("record(\(machine, privacy: .public)): failed to secure or install staged ledger, removing temp file (\(nsError.domain, privacy: .public):\(nsError.code, privacy: .public))")
                try? FileManager.checked.removeItem(at: staged)
            }
        }

        /// Machine `machine`'s chat variables now: dependency values, then the folder's current plain values (the
        /// folder wins), then each secret's placeholder; each a name the machine takes (``CloudMachineSecrets/isName(_:)``).
        /// A folder name that looks like a secret is never read here, even from a ledger written before secrets went
        /// through the vault: its value never goes to the machine.
        public static func values(machine: String, at url: URL) -> [(name: String, value: String)] {
            guard let entry = load(url)[machine] else { return [] }
            var vars = entry.dependency.sorted { $0.key < $1.key }.map {
                AgentPaneCloudEnvVar(name: $0.key, source: .dependency(environment: nil, value: $0.value))
            }
            vars += entry.folder.sorted { $0.key < $1.key }.filter { !AgentPaneCloudFolderEnv.looksSecret($0.key) }.map {
                AgentPaneCloudEnvVar(name: $0.key, source: .folder(file: $0.value))
            }
            let plain = AgentPaneCloudEnvVar.values(vars, cwd: entry.cwd)
            let routed = (entry.routed ?? [:]).sorted { $0.key < $1.key }.map { (name: $0.key, value: $0.value) }
            let routedNames = Set(routed.map(\.name))
            return (plain.filter { !routedNames.contains($0.name) } + routed).filter { CloudMachineSecrets.isName($0.name) }
        }

        /// `declared` with `chat` over it: a name the chat sets replaces the declared value (the person picked it for
        /// this chat); every other declared value stays.
        public static func merged(declared: [(name: String, value: String)], chat: [(name: String, value: String)]) -> [(name: String, value: String)] {
            let chatNames = Set(chat.map(\.name))
            return declared.filter { !chatNames.contains($0.name) } + chat
        }
    }
}
