import CmuxNextCompat
public import Foundation

extension AgentPaneComposerSetting {
    /// Parsed `agentPane.newChatsIn` placement preference: `"local"`, `"cloud"`, `"auto"`, or `"peer:<name>"`.
    public nonisolated enum NewChatPlacement: Equatable, Hashable, Sendable {
        case local
        case cloud
        case auto
        case peer(String)

        private static let peerPrefix = "peer:"

        public init?(rawValue: String) {
            switch rawValue {
            case "local":
                self = .local
            case "cloud":
                self = .cloud
            case "auto":
                self = .auto
            default:
                guard rawValue.hasPrefix(Self.peerPrefix) else { return nil }
                let name = String(rawValue.dropFirst(Self.peerPrefix.count))
                guard Self.isValidPeerName(name) else { return nil }
                self = .peer(name)
            }
        }

        public var rawValue: String {
            switch self {
            case .local: "local"
            case .cloud: "cloud"
            case .auto: "auto"
            case .peer(let name): "\(Self.peerPrefix)\(name)"
            }
        }

        /// Valid peer name after `"peer:"`: non-empty printable ASCII with no whitespace or path separators.
        public static func isValidPeerName(_ name: String) -> Bool {
            guard !name.isEmpty else { return false }
            return name.utf8.allSatisfy { byte in
                byte >= 0x21 && byte <= 0x7E && byte != 0x2F && byte != 0x5C
            }
        }

        /// Legacy two-case `AgentPaneNewChatPlace` projection for schema compatibility.
        public var legacyPlace: AgentPaneNewChatPlace {
            switch self {
            case .cloud: .cloud
            case .local, .auto, .peer: .local
            }
        }
    }

    /// Resolved Turn-0 execution target (`local`, `cloud`, or `peer:<name>`).
    public nonisolated enum ResolvedRunLocation: Equatable, Hashable, Sendable {
        case local
        case cloud
        case peer(String)

        public var rawValue: String {
            switch self {
            case .local: "local"
            case .cloud: "cloud"
            case .peer(let name): "peer:\(name)"
            }
        }
    }

    /// Portable execution preference declared in `.cmux/setup.json` (`placement.prefer`).
    public nonisolated enum RepoPlacementPreference: String, Equatable, Hashable, Sendable {
        case local
        case remote
        case devbox
        case cloud

        public init?(parsing raw: String) {
            self.init(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
    }

    /// Actionable placement hint parsed from `.cmux/setup.json` (mirrors `acpmux::placement::repo_manifest`).
    public nonisolated struct RepoPlacementHint: Equatable, Hashable, Sendable {
        public static let setupManifestRelativePath = ".cmux/setup.json"
        public static let maxWalkDepth = 32
        public static let maxManifestBytes = 64 * 1024

        public var prefer: RepoPlacementPreference?
        public var localGitFetchRestricted: Bool

        public init(prefer: RepoPlacementPreference? = nil, localGitFetchRestricted: Bool = false) {
            self.prefer = prefer
            self.localGitFetchRestricted = localGitFetchRestricted
        }

        public var isEmpty: Bool { prefer == nil && !localGitFetchRestricted }

        /// Whether the hint prefers executing off the local machine.
        public var prefersRemote: Bool {
            switch prefer {
            case .local: false
            case .remote, .devbox, .cloud: true
            case nil: localGitFetchRestricted
            }
        }

        /// Parse a `.cmux/setup.json` JSON document fail-open (`nil` on malformed JSON or empty hints).
        public static func parse(_ text: String) -> RepoPlacementHint? {
            guard let data = text.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            let block: [String: Any]
            if let placement = root["placement"] {
                guard let dict = placement as? [String: Any] else { return nil }
                block = dict
            } else if let execution = root["execution"] as? [String: Any] {
                block = execution
            } else {
                return nil
            }
            let prefer = (block["prefer"] as? String).flatMap(RepoPlacementPreference.init(parsing:))
            let restricted = (block["localGitFetchRestricted"] as? Bool) == true
            let hint = RepoPlacementHint(prefer: prefer, localGitFetchRestricted: restricted)
            return hint.isEmpty ? nil : hint
        }

        /// Walk up from `directory` (bounded by `maxWalkDepth`, `.git`, and `home`) to load `.cmux/setup.json` fail-open.
        public static func load(
            forDirectory directory: URL,
            home: URL? = FileManager.default.homeDirectoryForCurrentUser,
            fileManager: FileManager = .default
        ) -> RepoPlacementHint? {
            guard directory.isFileURL else { return nil }
            let start = directory.standardizedFileURL.resolvingSymlinksInPath()
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: start.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            let homePath = home?.standardizedFileURL.path
            let homeResolvedPath = home?.standardizedFileURL.resolvingSymlinksInPath().path

            var dir = start
            for _ in 0..<maxWalkDepth {
                if let homePath, dir.path == homePath { break }
                if let homeResolvedPath, dir.path == homeResolvedPath { break }
                if let result = readManifest(in: dir, fileManager: fileManager) {
                    return result
                }
                if (try? fileManager.attributesOfItem(atPath: dir.appendingPathComponent(".git").path)) != nil {
                    break
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
            return nil
        }

        private static func readManifest(in dir: URL, fileManager: FileManager) -> RepoPlacementHint?? {
            let setupURL = dir.appendingPathComponent(setupManifestRelativePath, isDirectory: false)
            let cmuxDir = setupURL.deletingLastPathComponent()
            guard let cmuxAttrs = try? fileManager.attributesOfItem(atPath: cmuxDir.path) else { return nil }
            let cmuxType = cmuxAttrs[.type] as? FileAttributeType
            if cmuxType == .typeSymbolicLink { return .some(nil) }
            guard cmuxType == .typeDirectory else { return nil }

            guard let fileAttrs = try? fileManager.attributesOfItem(atPath: setupURL.path) else { return nil }
            let fileType = fileAttrs[.type] as? FileAttributeType
            if fileType == .typeSymbolicLink || fileType != .typeRegular { return .some(nil) }
            if let size = fileAttrs[.size] as? Int, size > maxManifestBytes { return .some(nil) }
            guard let data = try? Data(blockingContentsOf: setupURL),
                  data.count <= maxManifestBytes,
                  let text = String(data: data, encoding: .utf8) else { return .some(nil) }
            return .some(parse(text))
        }
    }

    /// Context for Turn-0 placement resolution (mirrors `runLocationDefault.ts` `Turn0PlacementContext`).
    public nonisolated struct Turn0PlacementContext: Equatable, Sendable {
        public var repoHint: RepoPlacementHint?
        public var peers: [String]
        public var peerConnected: [String: Bool]
        public var peerHealthy: [String: Bool]
        public var peerKinds: [String: String]
        public var defaultMachine: String?
        public var cloudAvailable: Bool

        public init(
            repoHint: RepoPlacementHint? = nil,
            peers: [String] = [],
            peerConnected: [String: Bool] = [:],
            peerHealthy: [String: Bool] = [:],
            peerKinds: [String: String] = [:],
            defaultMachine: String? = nil,
            cloudAvailable: Bool = true
        ) {
            self.repoHint = repoHint
            self.peers = peers
            self.peerConnected = peerConnected
            self.peerHealthy = peerHealthy
            self.peerKinds = peerKinds
            self.defaultMachine = defaultMachine
            self.cloudAvailable = cloudAvailable
        }
    }

    private static let reservedDefaultMachines: Set<String> = ["local", "auto", "auto-build"]

    /// Select the best healthy connected devbox peer from `context`, preferring `defaultMachine` when eligible.
    public static func selectHealthyDevboxPeer(in context: Turn0PlacementContext) -> String? {
        let eligible = context.peers.filter { peer in
            guard NewChatPlacement.isValidPeerName(peer) else { return false }
            if context.peerConnected[peer] == false { return false }
            if context.peerHealthy[peer] == false { return false }
            return context.peerKinds[peer] != "cloud"
        }
        guard !eligible.isEmpty else { return nil }
        if let rawDefault = context.defaultMachine?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawDefault.isEmpty,
           !reservedDefaultMachines.contains(rawDefault.lowercased()) {
            if let exact = eligible.first(where: { $0 == rawDefault }) { return exact }
            let lower = rawDefault.lowercased()
            let matches = eligible.filter { $0.lowercased() == lower }
            if matches.count == 1 { return matches[0] }
        }
        return eligible[0]
    }

    /// Resolve a `.cmux/setup.json` repo hint into a concrete `ResolvedRunLocation` given peer & Cloud health.
    public static func resolveRepoHintLocation(in context: Turn0PlacementContext) -> ResolvedRunLocation? {
        guard let hint = context.repoHint else { return nil }
        switch hint.prefer {
        case .local:
            return .local
        case .cloud:
            if context.cloudAvailable { return .cloud }
            if hint.localGitFetchRestricted, let peer = selectHealthyDevboxPeer(in: context) {
                return .peer(peer)
            }
            return nil
        case .devbox, .remote:
            if let peer = selectHealthyDevboxPeer(in: context) { return .peer(peer) }
            return context.cloudAvailable ? .cloud : nil
        case nil:
            guard hint.localGitFetchRestricted else { return nil }
            if let peer = selectHealthyDevboxPeer(in: context) { return .peer(peer) }
            return context.cloudAvailable ? .cloud : nil
        }
    }

    /// Resolve where a new chat runs at Turn 0 (mirrors `runLocationDefault.ts` `newChatRunLocation`).
    public static func resolveTurn0Placement(
        newChatsIn: NewChatPlacement,
        folderDefault: ResolvedRunLocation? = nil,
        picked: ResolvedRunLocation? = nil,
        context: Turn0PlacementContext = Turn0PlacementContext()
    ) -> ResolvedRunLocation? {
        switch newChatsIn {
        case .cloud:
            return .cloud
        case .peer(let name):
            return .peer(name)
        case .local, .auto:
            if let picked { return picked }
            if let folderDefault { return folderDefault }
            if let hintTarget = resolveRepoHintLocation(in: context) { return hintTarget }
            if newChatsIn == .auto, let devbox = selectHealthyDevboxPeer(in: context) {
                return .peer(devbox)
            }
            return nil
        }
    }
}
