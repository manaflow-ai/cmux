import CmuxNextCompat
import Darwin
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

    /// The extra folders a new chat sees beside its cwd: one that is gone (a temporary folder a
    /// reboot wiped, a removed worktree) is dropped from the start, never a refusal of it.
    static let extraFolderKeys = ["additionalDirectories", "directories", "folders", "roots"]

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
        /// Broad folders above `~` (e.g. `/`) explicitly confirmed via "Trust folder": exact match only.
        public var confirmedExactFolders: [String] = []
        /// The pane's cmux workspace key (`_meta.acpmux.workspaceId`).
        public var workspaceID: String?
        /// Inherited host folders; if missing after reboot, re-resolves instead of refusing.
        public var inheritedCwds: [String] = []
        /// Adopted terminal agent metadata (`_meta.acpmux.endsTerminal`).
        public var endsTerminal: AgentPaneAdopt?

        public init(roots: [String], gestureRoots: [String] = [], fillCwd: String? = nil, agentHome: AgentHomeFill? = nil,
                    home: String? = nil, granted: [String] = [], confirmedExactFolders: [String] = [],
                    workspaceID: String? = nil, inheritedCwds: [String] = []) {
            self.inheritedCwds = inheritedCwds; self.roots = roots; self.gestureRoots = gestureRoots
            self.fillCwd = fillCwd; self.agentHome = agentHome; self.home = home; self.granted = granted
            self.confirmedExactFolders = confirmedExactFolders; self.workspaceID = workspaceID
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

    static func checkNow(_ text: String, scope: Scope) -> Result<Checked, Refusal> {
        // Parsed every time: a substring test would miss an escaped key ("c\u0077d").
        guard var object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            return .success(Checked(text: text, gestureRootsUsed: []))
        }
        let method = object["method"] as? String
        let id = object["id"].flatMap(AcpmuxPaneMethods.rawID)
        let userHome = scope.home.flatMap(canonical)
        let homeOrAbove = { (path: String) in path == "/" || userHome.map { contains(root: path, path: $0) } == true }
        // The home folder is a root only when the user granted it (`workspace.useFolder`), and
        // nothing above it ever is: not from the host's roots, not from the New Tab page's open
        // folders (a terminal at `~` lists `~` there), not from a grant (cx-nn3e).
        var context = Context(roots: scope.roots.compactMap(canonical).filter { !homeOrAbove($0) }
                                  + scope.granted.compactMap(canonical).filter { $0 == userHome || !homeOrAbove($0) },
                              gestureRoots: scope.gestureRoots.compactMap(canonical).filter { !homeOrAbove($0) },
                              exactFolders: Set(scope.confirmedExactFolders.compactMap(canonical)),
                              home: userHome)
        // The agent-home folder is a root once it exists (a running chat may still name it).
        if let fill = scope.agentHome, let path = fill.home.path(for: fill.workspace), canonical(path) == path, !homeOrAbove(path) {
            context.roots.append(path)
        }
        var params = object["params"]
        var peerCwd: String?
        var peerFolders: [String]?
        // Trust questions on a peer carry the owner explicitly at the top level. The folder
        // exists on that machine, so this Mac checks only the same absolute/NUL/length shape as
        // a peer start and preserves the spelling for the owning daemon.
        if method == "acp.trust.get" || method == "acp.trust.set" {
            var fields = params as? [String: Any] ?? [:]
            if let peer = fields["peer"] as? String, !peer.isEmpty {
                guard let cwd = fields.removeValue(forKey: "cwd") as? String, isPeerFolder(cwd) else {
                    return .failure(Refusal(error: .pathInvalid, requestID: id, method: method))
                }
                peerCwd = cwd
                params = fields
            } else if method == "acp.trust.get", let cwd = fields["cwd"] as? String {
                // A read of a folder's trust answer reaches nothing in it, so it is not held to the
                // pane's roots: a chat opened from the CLI (`cmux agents chat new --cwd`) lands in a
                // workspace whose roots need not hold its folder, and a refused read left the pane
                // with a stale question it could not clear (cmux#66062). Shape only, as named.
                guard isPeerFolder(cwd) else { return .failure(Refusal(error: .pathInvalid, requestID: id, method: method)) }
                fields.removeValue(forKey: "cwd")
                peerCwd = cwd
                params = fields
            }
        }
        // Product rule 1: session/new (adopt too) without a cwd gets the pane's workspace root;
        // without one, the workspace's agent-home folder, made now. Never the home folder.
        // Do not work in a project (`_meta.acpmux.noProject`, the new chat's project picker,
        // cx-9g0w) skips the root: the chat starts in the agent-home folder. The key is the
        // pane's own and never reaches acpmux.
        if method == "session/new" {
            var fields = params as? [String: Any] ?? [:]
            // A GitHub repository with no folder (`github:owner/name`): only a Cloud start clones one.
            if let cwd = fields["cwd"] as? String, AgentPaneGitHubFolder.isRepository(cwd) {
                return .failure(Refusal(error: .pathInvalid, requestID: id, method: method, reason: AgentPaneGitHubFolder.cloudOnlyReason))
            }
            var meta = fields["_meta"] as? [String: Any]
            var acpmux = meta?["acpmux"] as? [String: Any]
            let noProject = acpmux?["noProject"] as? Bool == true
            let onPeer = startsOnPeer(acpmux)
            let hadNoProject = acpmux?.removeValue(forKey: "noProject") != nil
            // The pane's workspace, which acpmux holds the chat to (its sub-session limit, its
            // computer use display); the host's value, never the page's.
            let namesAgent = stampEndsTerminal(&acpmux, of: scope.endsTerminal)
            if stampWorkspace(&acpmux, id: scope.workspaceID) || hadNoProject || namesAgent {
                meta = meta ?? [:]
                meta?["acpmux"] = acpmux
                fields["_meta"] = meta
                context.changed = true
            }
            // A folder that no longer exists on this Mac (a reboot wiped a temporary folder, a
            // worktree was removed): one the host handed the page re-resolves as no folder; an
            // extra folder is dropped; only a cwd the person named is refused, naming it. A cwd in
            // the agent-home folders is "No folder", never the person's pick, so a missing one is made
            // again rather than refused (persona walk P1 step 0a082d21: a fresh New Tab on "No folder"
            // showed "That folder no longer exists").
            if !onPeer {
                if let cwd = fields["cwd"] as? String, canonical(cwd) == nil {
                    guard scope.inheritedCwds.contains(cwd) || scope.agentHome?.home.contains(cwd) == true else {
                        logger.error("agent pane start refused: folder \(cwd, privacy: .public) no longer exists")
                        return .failure(Refusal(error: .pathInvalid, requestID: id, method: method,
                                                reason: missingReason, missingPath: cwd))
                    }
                    logger.notice("agent pane start: inherited folder \(cwd, privacy: .public) no longer exists, re-resolving")
                    fields.removeValue(forKey: "cwd")
                    context.changed = true
                }
                for key in extraFolderKeys {
                    guard let list = fields[key] as? [Any] else { continue }
                    let kept = list.filter { item in
                        guard let path = item as? String, canonical(path) == nil else { return true }
                        logger.notice("agent pane start: dropped extra folder \(path, privacy: .public), it no longer exists")
                        return false
                    }
                    guard kept.count != list.count else { continue }
                    if kept.isEmpty { fields.removeValue(forKey: key) } else { fields[key] = kept }
                    context.changed = true
                }
            }
            // A peer without an explicit folder chooses its own default. This Mac's workspace
            // and agent-home paths must never fill a request for another machine.
            if fields["cwd"] == nil, !onPeer {
                // A workspace root that is gone (after a reboot) fills nothing: agent-home does.
                if !noProject, let fill = scope.fillCwd, let real = canonical(fill), !homeOrAbove(real) {
                    fields["cwd"] = fill
                } else if let agentHome = scope.agentHome, case .success(let path) = agentHome.home.made(agentHome.workspace) {
                    fields["cwd"] = path
                    if !context.roots.contains(path) { context.roots.append(path) }
                } else {
                    // Named, so the page and `chat.composer.get`'s start_refused say which fill failed
                    // (feature-flows walk 46238585289: a Customize chat at launch read only
                    // "transport.path_invalid", naming neither).
                    let reason = scope.agentHome == nil ? noStartFolderReason : agentHomeUnmadeReason
                    var workspaceFolder = "none"
                    if let fill = scope.fillCwd {
                        if noProject {
                            workspaceFolder = fill + " (no project asked)"
                        } else if let real = canonical(fill) {
                            workspaceFolder = homeOrAbove(real) ? real + " (the home folder or above)" : real
                        } else {
                            workspaceFolder = fill + " (gone)"
                        }
                    }
                    var agentHomeText = "unknown (no workspace holds the chat)"
                    var detail: String?
                    if let agentHome = scope.agentHome, case .failure(let unmade) = agentHome.home.made(agentHome.workspace) {
                        agentHomeText = agentHome.workspace + " not made: " + unmade.why
                        detail = "agent-home not made: " + unmade.why
                    }
                    logger.error("agent pane start refused: \(reason, privacy: .public), workspace folder \(workspaceFolder, privacy: .public), agent-home \(agentHomeText, privacy: .public)")
                    return .failure(Refusal(error: .pathInvalid, requestID: id, method: method, reason: reason, detail: detail))
                }
                context.changed = true
            } else if onPeer, fields["cwd"] != nil {
                // A start on another machine (an ssh peer): its folder is that machine's, which
                // this Mac's disk and roots say nothing about. Only its shape is checked here, it
                // goes as the page named it, and that machine's acpmux checks it (cx-k21v).
                guard let cwd = fields.removeValue(forKey: "cwd") as? String, isPeerFolder(cwd) else {
                    return .failure(Refusal(error: .pathInvalid, requestID: id, method: method))
                }
                peerCwd = cwd
            }
            // The folders a chat on another machine sees beside its own are that machine's too:
            // shape only, as its `cwd`.
            if onPeer, let dirs = fields["additionalDirectories"], !(dirs is NSNull) {
                guard let list = dirs as? [String], list.allSatisfy(isPeerFolder) else {
                    return .failure(Refusal(error: .pathInvalid, requestID: id, method: method))
                }
                fields.removeValue(forKey: "additionalDirectories")
                peerFolders = list
            }
            params = fields
        }
        guard let params else { return .success(Checked(text: text, gestureRootsUsed: [])) }
        var checked: Any
        do {
            checked = try rewrite(params, context: &context)
            if peerCwd != nil || peerFolders != nil, var fields = checked as? [String: Any] {
                if let peerCwd { fields["cwd"] = peerCwd }
                if let peerFolders { fields["additionalDirectories"] = peerFolders }
                checked = fields
            }
        } catch let refusal as Refusal {
            return .failure(Refusal(error: refusal.error, requestID: id, method: method, outsidePath: refusal.outsidePath,
                                    outsideIsHomeOrAbove: refusal.outsideIsHomeOrAbove, reason: refusal.reason,
                                    missingPath: refusal.missingPath, detail: refusal.detail))
        } catch {
            return .failure(Refusal(error: .invalidFrame, requestID: id, method: method))
        }
        let used = Array(context.used)
        guard context.changed else { return .success(Checked(text: text, gestureRootsUsed: used)) }
        object["params"] = checked
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else {
            return .failure(Refusal(error: .invalidFrame, requestID: id, method: method))
        }
        return .success(Checked(text: String(decoding: data, as: UTF8.self), gestureRootsUsed: used))
    }

    struct Context {
        var roots: [String]
        var gestureRoots: [String]
        /// Explicitly confirmed broad folders matched by exact canonical equality only (never subtree).
        var exactFolders: Set<String> = []
        /// The user's canonical home folder, if any.
        var home: String? = nil
        var changed = false
        var used: Set<String> = []
    }

    /// `value` with every folder field made canonical; throws the refusal of the first bad one.
    static func rewrite(_ value: Any, context: inout Context) throws -> Any {
        if var object = value as? [String: Any] {
            for (key, inner) in object {
                if keys.contains(key) {
                    object[key] = try folder(inner, key: key, context: &context)
                    context.changed = true
                } else {
                    object[key] = try rewrite(inner, context: &context)
                }
            }
            return object
        }
        if let list = value as? [Any] { return try list.map { try rewrite($0, context: &context) } }
        return value
    }

    /// One folder field's value (a path, or a list of paths), canonical and inside a root.
    static func folder(_ value: Any, key: String, context: inout Context) throws -> Any {
        if let list = value as? [Any] { return try list.map { try folder($0, key: key, context: &context) } }
        guard let path = value as? String, let resolved = canonical(path), key == "path" || isDirectory(resolved) else {
            // A folder that is gone names itself, so the page can say which and offer another.
            if let path = value as? String, path.hasPrefix("/"), !path.utf8.contains(0), canonical(path) == nil {
                throw Refusal(error: .pathInvalid, requestID: nil, method: nil, reason: missingReason, missingPath: path)
            }
            throw Refusal(error: .pathInvalid, requestID: nil, method: nil)
        }
        if context.roots.contains(where: { contains(root: $0, path: resolved) }) { return resolved }
        if context.exactFolders.contains(resolved) { return resolved }
        if let root = context.gestureRoots.first(where: { contains(root: $0, path: resolved) }) {
            context.used.insert(root)
            return resolved
        }
        let homeOrAbove = resolved == "/" || context.home.map { contains(root: resolved, path: $0) } == true
        throw Refusal(error: .pathOutsideRoots, requestID: nil, method: nil, outsidePath: resolved, outsideIsHomeOrAbove: homeOrAbove)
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
        // A seam of the main-thread blocking detector: realpath and getattrlist wait on the disk, 1.1 s and
        // 10.9 s on the main thread in Leo's NIGHTLY (https://github.com/manaflow-ai/cmux/issues/79960).
        assertBlockingAllowed(.fileIO)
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
        assertBlockingAllowed(.fileIO)
        var info = stat()
        return stat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    /// ``canonical(_:)`` of a folder the account names (the home folder, the state root, a sensitive folder in
    /// home): read from the disk the first time (off the main thread when ``warmStableFolders(_:)`` ran first),
    /// then answered from memory, and read again off the main thread when the answer is older than
    /// ``stableFolderRefresh`` seconds. The main actor asks for these on every New Tab page, reply link and
    /// chat root (``AgentHome/standard``, ``AgentPanePrimaryRoot/resolve()``, a chat's roots), where the read
    /// waited up to 10.9 s on `getattrlist` under load (https://github.com/manaflow-ai/cmux/issues/79960).
    /// Not for a folder that moves or goes as work goes on (a project, a session's cwd).
    public static func stableCanonical(_ path: String) -> String? {
        let now = ProcessInfo.processInfo.systemUptime
        let known = stableFolders.withLock { state -> String?? in
            guard let entry = state.answers[path] else { return nil }
            if now - entry.read > stableFolderRefresh, state.reading.insert(path).inserted {
                // task-owner: one realpath of an account folder whose answer aged; it lands in the map, nothing waits for it
                Task.detached(priority: .utility) {
                    readStable(path)
                    _ = stableFolders.withLock { $0.reading.remove(path) }
                }
            }
            return .some(entry.canonical)
        }
        if let known { return known }
        return readStable(path)
    }

    /// Reads `paths` into ``stableCanonical(_:)``'s memory; call it off the main thread.
    public static func warmStableFolders(_ paths: [String]) {
        for path in paths { readStable(path) }
    }

    /// How old (seconds) a ``stableCanonical(_:)`` answer may be before it is read again, off the main thread.
    static let stableFolderRefresh: TimeInterval = 30

    @discardableResult
    private static func readStable(_ path: String) -> String? {
        let canonical = canonical(path)
        let read = ProcessInfo.processInfo.systemUptime
        stableFolders.withLock { state in
            if state.answers.count >= 128, state.answers[path] == nil { state.answers.removeAll() }
            state.answers[path] = (canonical, read)
        }
        return canonical
    }

    private struct StableFolders {
        /// path -> its canonical form (nil: none) and when it was read (`systemUptime`).
        var answers: [String: (canonical: String?, read: TimeInterval)] = [:]
        /// The paths being read again off the main thread.
        var reading: Set<String> = []
    }

    /// Held only for a dictionary read or write, never across the disk.
    private static let stableFolders = Mutex(StableFolders())

    /// Whether canonical `path` is canonical `root` or under it, by components.
    static func contains(root: String, path: String) -> Bool {
        let rootParts = root.split(separator: "/", omittingEmptySubsequences: true)
        let pathParts = path.split(separator: "/", omittingEmptySubsequences: true)
        return pathParts.count >= rootParts.count && zip(rootParts, pathParts).allSatisfy { $0 == $1 }
    }
}
