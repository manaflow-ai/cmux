import Darwin
internal import CCmuxAgentPanePolicyFFI
public import Foundation
import os

/// Limits every path a page frame names (`params.cwd`, `params.path`) to the pane's workspace
/// roots, the folders the Swift host knows for this pane (origin lead rule): the path is made
/// canonical first (`realpath`: absolute, existing, symlinks and `..` resolved), then checked
/// against each canonical root by path components, never by string prefix. A canonical path is
/// what the daemon receives. Anything else is refused with a typed error. The daemon checks again
/// (an existing canonical directory; a preset's pinned cwd wins), in its own lane. A new chat on
/// another machine names that machine's folder: only its shape is checked (``isPeerFolder(_:)``).
nonisolated enum AcpmuxPathPolicy {
    /// The params a page frame may name a folder in, at any depth (C1): each value is a path or a
    /// list of paths. Every one of them must be a directory, except `path`, which may be a file.
    /// The reason of a `transport.path_invalid` whose folder is gone (``Refusal/missingPath``).
    public static let missingReason = "path.missing"
    /// The reason of a local new chat with no folder to start in: the workspace's folder is none, gone
    /// or the home folder, and no workspace's agent-home is known for the chat.
    public static let noStartFolderReason = "path.no_start_folder"
    /// As ``noStartFolderReason``, with the workspace's agent-home known but not made on disk.
    public static let agentHomeUnmadeReason = "path.agent_home_unmade"

    /// The longest folder a start on another machine may name, in UTF-8 bytes (Linux `PATH_MAX`;
    /// path_policy.rs `PEER_FOLDER_MAX_BYTES` checks it).
    static let peerFolderMaxBytes = 4096

    static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "agent-pane.paths")

    public static let keys = ["cwd", "path", "additionalDirectories", "directory", "directories", "workingDirectory",
                              "folder", "folders", "root", "roots", "worktree", "worktreePath"]

    /// Why a path was refused, and the refused request's id (raw JSON) to answer it.
    public nonisolated struct Refusal: Error, Equatable, Sendable {
        public var error: AgentPaneTransportError
        public var requestID: String?
        public var method: String?
        /// The canonical path that is outside every root (the host may offer to add it).
        public var outsidePath: String? = nil
        /// Whether ``outsidePath`` is the user's home folder or above it: never a root by a plain
        /// click (cx-nn3e); the pane asks about it first (`workspace.useFolder`).
        public var outsideIsHomeOrAbove = false
        /// Why, as a code the page words (``AgentPaneGitHubFolder/cloudOnlyReason``); nil for most refusals.
        public var reason: String?
        /// The folder the person named that no longer exists (reason ``missingReason``): the page
        /// says "The folder X no longer exists. Pick another folder." with it.
        public var missingPath: String?
        /// Which rule refused, in words the page shows after the code (``AgentHome/Unmade``); nil for most.
        public var detail: String?

        public init(error: AgentPaneTransportError, requestID: String?, method: String?, outsidePath: String? = nil,
                    outsideIsHomeOrAbove: Bool = false, reason: String? = nil, missingPath: String? = nil, detail: String? = nil) {
            self.error = error
            self.requestID = requestID
            self.method = method
            self.outsidePath = outsidePath
            self.outsideIsHomeOrAbove = outsideIsHomeOrAbove
            self.reason = reason
            self.missingPath = missingPath
            self.detail = detail
        }

        public static func == (lhs: Refusal, rhs: Refusal) -> Bool {
            lhs.error == rhs.error && lhs.requestID == rhs.requestID && lhs.method == rhs.method
        }
    }

    /// The folders a pane's frames may name.
    public nonisolated struct Scope: Sendable {
        /// The host's own roots: the workspace's local tab folders, the handshake's cwd, the new
        /// tab page's cwd, and folders the user added or picked.
        public var roots: [String]
        /// Folders that are roots only when the user picked one by a gesture (the new tab page's
        /// project scan and open folders); a frame under one must use a gesture.
        public var gestureRoots: [String] = []
        /// The cwd a `session/new` (or adopt) without one gets (the pane's workspace root); nil
        /// gives it ``agentHome``, and without that refuses it with `transport.path_invalid`.
        public var fillCwd: String? = nil
        /// The workspace's agent-home folder (AGENT-CWD-FOR-FOLDERLESS-WORKSPACE): a root once it
        /// exists, and made here as the cwd of a new chat that has no other.
        public var agentHome: AgentHomeFill? = nil
        /// The user's home folder. It and its ancestors are never a root from ``roots`` or a filled
        /// cwd (an inherited or default folder would widen the page's reach to the whole home
        /// folder); only ``granted`` may hold it.
        public var home: String? = nil
        /// Folders the user added or picked by a gesture: roots as given.
        public var granted: [String] = []
        /// The pane's cmux workspace key, from the host (never the page): a local `session/new`
        /// carries it as `_meta.acpmux.workspaceId` (``stampWorkspace(_:id:)``).
        public var workspaceID: String?
        /// The folders the host itself handed the page as a new chat's folder (the handshake's,
        /// the tab's, the workspace's), as given: a `session/new` cwd equal to one that no longer
        /// exists was never the person's pick, so it re-resolves like a missing cwd (to
        /// ``fillCwd``, else ``agentHome``) instead of refusing the start (a reboot wipes them).
        public var inheritedCwds: [String] = []

        public init(roots: [String], gestureRoots: [String] = [], fillCwd: String? = nil, agentHome: AgentHomeFill? = nil,
                    home: String? = nil, granted: [String] = [], workspaceID: String? = nil, inheritedCwds: [String] = []) {
            self.inheritedCwds = inheritedCwds
            self.roots = roots
            self.gestureRoots = gestureRoots
            self.fillCwd = fillCwd
            self.agentHome = agentHome
            self.home = home
            self.granted = granted
            self.workspaceID = workspaceID
        }
    }

    /// A checked frame: its text with every folder canonical, and the gesture roots it used.
    public nonisolated struct Checked: Equatable, Sendable {
        public var text: String
        public var gestureRootsUsed: [String]
    }

    /// `text` checked against `scope`, or the refusal. Off the main actor: it touches the disk.
    @concurrent public static func check(_ text: String, scope: Scope) async -> Result<Checked, Refusal> {
        checkNow(text, scope: scope)
    }

    /// The frame with only trusted `roots` (tests and callers without a scope).
    static func checkNow(_ text: String, roots: [String]) -> Result<String, Refusal> {
        checkNow(text, scope: Scope(roots: roots)).map(\.text)
    }

    /// The rule itself is Rust's (cmux-agent-pane-policy `path_check`, path_policy.rs). This host
    /// only reads the disk when Rust asks: each path's canonical form, whether it is a folder,
    /// whether the agent-home folders hold it, and making the agent-home folder. The run's log lines
    /// come back as notes. If Rust cannot answer, the frame is refused (fail closed).
    static func checkNow(_ text: String, scope: Scope) -> Result<Checked, Refusal> {
        var request: [String: Any] = ["frame": text, "scope": scopeJSON(scope), "resolved": [[String: Any]]()]
        var resolved: [[String: Any]] = []
        // A run asks for its reads in one round, then for the agent-home folder, then for that
        // folder's read: a few rounds at most.
        for _ in 0..<8 {
            guard let answer = pathCheck(request) else { break }
            if let paths = answer["resolve"] as? [String] {
                for path in paths {
                    let real = canonical(path)
                    resolved.append(["path": path, "canonical": real ?? NSNull(), "dir": real.map(isDirectory) ?? false,
                                     "in_agent_home": scope.agentHome?.home.contains(path) ?? false])
                }
                request["resolved"] = resolved
                continue
            }
            if answer["ensure_agent_home"] as? Bool == true {
                switch scope.agentHome.map({ $0.home.made($0.workspace) }) {
                case .success(let path)?: request["ensured"] = path
                case .failure(let unmade)?: request["ensured"] = NSNull(); request["unmade"] = unmade.why
                case nil: request["ensured"] = NSNull()
                }
                continue
            }
            for note in answer["notes"] as? [[String: Any]] ?? [] {
                let line = note["text"] as? String ?? ""
                if note["level"] as? String == "error" {
                    logger.error("\(line, privacy: .public)")
                } else {
                    logger.notice("\(line, privacy: .public)")
                }
            }
            if let refusal = answer["refusal"] as? [String: Any] {
                return .failure(Refusal(error: AgentPaneTransportError(rawValue: refusal["error"] as? String ?? "") ?? .invalidFrame,
                                        requestID: refusal["id"] as? String, method: refusal["method"] as? String,
                                        outsidePath: refusal["outside_path"] as? String,
                                        outsideIsHomeOrAbove: refusal["outside_is_home_or_above"] as? Bool ?? false,
                                        reason: refusal["reason"] as? String, missingPath: refusal["missing_path"] as? String,
                                        detail: refusal["detail"] as? String))
            }
            return .success(Checked(text: answer["text"] as? String ?? text,
                                    gestureRootsUsed: answer["gesture_roots_used"] as? [String] ?? []))
        }
        logger.error("agent pane path check: no answer from path_check")
        let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any]
        return .failure(Refusal(error: .invalidFrame, requestID: object?["id"].flatMap(AcpmuxPaneMethods.rawID),
                                method: object?["method"] as? String))
    }

    /// `scope` as `path_check` reads it (path_policy.rs `scope_of`).
    static func scopeJSON(_ scope: Scope) -> [String: Any] {
        var agentHome: Any = NSNull()
        if let fill = scope.agentHome {
            agentHome = ["path": fill.home.path(for: fill.workspace) ?? NSNull(), "workspace": fill.workspace] as [String: Any]
        }
        return ["roots": scope.roots, "gesture_roots": scope.gestureRoots, "fill_cwd": scope.fillCwd ?? NSNull(),
                "agent_home": agentHome, "home": scope.home ?? NSNull(), "granted": scope.granted,
                "workspace_id": scope.workspaceID ?? NSNull(), "inherited_cwds": scope.inheritedCwds]
    }

    /// One `path_check` call; nil when the request cannot be sent or Rust refuses it.
    static func pathCheck(_ request: [String: Any]) -> [String: Any]? {
        guard JSONSerialization.isValidJSONObject(request), let body = try? JSONSerialization.data(withJSONObject: request) else { return nil }
        var out = CmuxAgentPaneBytes(ptr: nil, len: 0)
        defer { cmux_agent_pane_policy_bytes_free(out) }
        let code = body.withUnsafeBytes { raw in
            cmux_agent_pane_policy_call(nil, "path_check", raw.bindMemory(to: UInt8.self).baseAddress, raw.count, &out)
        }
        guard code == 0, let bytes = out.ptr, out.len > 0 else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(bytes: bytes, count: out.len))) as? [String: Any]
    }

    /// Whether a page frame needs the disk check: it names a folder field at any depth, or it is a
    /// `session/new` (which gets a cwd when it names none). Parsed, never a substring test.
    public static func needsCheck(_ text: String) -> Bool {
        needsCheck((try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any])
    }

    /// The same for a frame already parsed.
    public static func needsCheck(_ object: [String: Any]?) -> Bool {
        guard let object else { return false }
        return object["method"] as? String == "session/new" || object["params"].map(namesFolder) == true
    }

    static func namesFolder(_ value: Any) -> Bool {
        if let object = value as? [String: Any] { return object.contains { keys.contains($0.key) || namesFolder($0.value) } }
        if let list = value as? [Any] { return list.contains(where: namesFolder) }
        return false
    }

    /// The canonical form of an absolute path that exists, nil otherwise: `realpath` (symlinks and
    /// `..` resolved), then each component in the filesystem's own spelling (APFS is case- and
    /// normalization-insensitive and realpath keeps the typed spelling), then NFC. Off the main
    /// actor (``check(_:roots:)``): it touches the disk.
    public static func canonical(_ path: String) -> String? {
        guard path.hasPrefix("/"), !path.utf8.contains(0), let resolved = realpath(path, nil) else { return nil }
        let real = String(cString: resolved)
        free(resolved)
        var spelled = ""
        for component in real.split(separator: "/", omittingEmptySubsequences: true) {
            let typed = spelled + "/" + component
            guard let stored = storedName(typed) else { return nil }
            spelled += "/" + stored
        }
        return (spelled.isEmpty ? "/" : spelled).precomposedStringWithCanonicalMapping
    }

    /// The name the filesystem stores for the last component of `path` (`getattrlist`
    /// `ATTR_CMN_NAME`, not following a final link: realpath already resolved them).
    static func storedName(_ path: String) -> String? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var buffer = [UInt8](repeating: 0, count: 4 + 8 + Int(NAME_MAX) * 3 + 1)
        let status = buffer.withUnsafeMutableBytes { raw in
            getattrlist(path, &request, raw.baseAddress, raw.count, UInt32(FSOPT_NOFOLLOW))
        }
        guard status == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> String? in
            // u_int32_t length, then attrreference_t {int32 offset (from the reference), u_int32 length}.
            let reference = 4
            let offset = Int(raw.loadUnaligned(fromByteOffset: reference, as: Int32.self))
            let length = Int(raw.loadUnaligned(fromByteOffset: reference + 4, as: UInt32.self))
            let start = reference + offset
            guard length > 1, start >= 0, start + length <= raw.count else { return nil }
            return String(decoding: raw[start..<(start + length - 1)], as: UTF8.self) // length counts the NUL
        }
    }

    static func isDirectory(_ path: String) -> Bool {
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// Whether canonical `path` is canonical `root` or under it, by components.
    static func contains(root: String, path: String) -> Bool {
        let rootParts = root.split(separator: "/", omittingEmptySubsequences: true)
        let pathParts = path.split(separator: "/", omittingEmptySubsequences: true)
        return pathParts.count >= rootParts.count && zip(rootParts, pathParts).allSatisfy { $0 == $1 }
    }
}
