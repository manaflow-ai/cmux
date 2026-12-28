import CmuxNextPageContract
import Foundation

/// What a diff tab shows, kept as its store tab's route (`page-tab-route-v1`) so a relaunched,
/// reopened or reloaded tab shows it again (#76283). The daemon keeps the route the tab was made
/// with and never updates it, so every kind of diff tab names itself at creation:
/// - a repository of this Mac: its root, a plain absolute path (the form older builds wrote);
/// - a repository another machine's session host reads (a remote chat's Changes): that machine's
///   id and the root there;
/// - a chat's own patch (``DiffChatPatch``): its title and the id of its saved copy
///   (``DiffChatPatchStore``), since the patch itself is too large for a route.
/// Before, the last two made no route, and the tab came back as a bare "Open a repository".
public nonisolated enum DiffTabRoute: Sendable, Equatable {
    case repository(root: String)
    case machine(id: String, root: String)
    case chatPatch(title: String, saved: String?)

    /// The route text; nil when the daemon would refuse it (over 4096 bytes, a control character).
    public var encoded: String? {
        let text: String
        switch self {
        case .repository(let root):
            text = root
        case .machine(let id, let root):
            text = Self.json(["machine": .string(id), "root": .string(root)])
        case .chatPatch(let title, let saved):
            var object: [String: JSONValue] = ["chat": .string(title)]
            if let saved { object["patch"] = .string(saved) }
            text = Self.json(object)
        }
        // The daemon refuses a longer route or one with a control character, and the whole tab with it.
        return DiffPathValidator().isValidRouteText(text) ? text : nil
    }

    /// `path` as it is when the daemon takes it as a route, else nil: it refuses the tab with the route.
    public static func plain(_ path: String?) -> String? {
        path.flatMap { DiffPathValidator().isValidRouteText($0) ? $0 : nil }
    }

    /// The route of `text`; nil for one this build does not know.
    public init?(_ text: String) {
        if text.hasPrefix("/") {
            self = .repository(root: text)
            return
        }
        guard text.hasPrefix("{"), let value = try? JSONValue.parse(Data(text.utf8)) else { return nil }
        if let id = value["machine"]?.stringValue, !id.isEmpty, let root = value["root"]?.stringValue, root.hasPrefix("/") {
            self = .machine(id: id, root: root)
        } else if let title = value["chat"]?.stringValue {
            let saved = value["patch"]?.stringValue.flatMap { DiffChatPatchStore.isID($0) ? $0 : nil }
            self = .chatPatch(title: title, saved: saved)
        } else {
            return nil
        }
    }

    public var isChatPatch: Bool {
        if case .chatPatch = self { true } else { false }
    }

    /// The id of a chat patch's saved copy.
    public var savedPatch: String? {
        if case .chatPatch(_, let saved) = self { saved } else { nil }
    }

    /// The tab's title before its view exists.
    public var title: String {
        switch self {
        case .repository(let root), .machine(_, let root):
            let name = (root as NSString).lastPathComponent
            return name.isEmpty || name == "/" ? DiffPageStrings.tabTitle : name
        case .chatPatch(let title, _):
            return title.isEmpty ? DiffPageStrings.tabTitle : title
        }
    }

    /// The route of a tab showing `chatPatch` (its copy `saved`), else repository `root` on this Mac or on
    /// machine `remote`; else the route it came back on (`restored`), shown or not.
    public static func of(root: String?, remote: String?, chatPatch: DiffChatPatch?, saved: String?, restored: DiffTabRoute?) -> DiffTabRoute? {
        if let chatPatch { return .chatPatch(title: chatPatch.title, saved: saved) }
        guard let root else { return restored }
        return remote.map { .machine(id: $0, root: root) } ?? .repository(root: root)
    }

    /// The machine a remote chat's repository is on.
    public var machineID: String? {
        if case .machine(let id, _) = self { id } else { nil }
    }

    /// The folder it names, on this Mac or on ``machineID``.
    public var root: String? {
        switch self {
        case .repository(let root), .machine(_, let root): root
        case .chatPatch: nil
        }
    }

    /// The repository it names, when the app can read it there (`reachable`: its machine is known).
    public func repository(reachable: Bool) -> DiffRepository? {
        switch self {
        case .repository(let root): DiffRepository(root: root, branch: nil, base: nil)
        case .machine(_, let root): reachable ? DiffRepository(root: root, branch: nil, base: nil) : nil
        case .chatPatch: nil
        }
    }

    /// Why a tab restored on `route` cannot show it before any read (nil: it tries):
    /// `shows` is whether the app could set up what it names (a remote chat's machine is known).
    /// No open makes an empty diff tab, so one with no route this build knows (none at all: a
    /// Cloud workspace's tab, one an older build made for a chat) says so too.
    public static func lost(_ route: DiffTabRoute?, shows: Bool, machineName: (String) -> String) -> DiffTabLost? {
        switch route {
        case .machine(let id, let root)? where !shows: DiffTabLost(.machine, path: root, machine: machineName(id))
        case .chatPatch(let title, nil)?: DiffTabLost(.chatPatch, path: title)
        case nil where !shows: DiffTabLost(.unknown)
        default: nil
        }
    }

    private static func json(_ object: [String: JSONValue]) -> String {
        JSONValue.object(object).compactText
    }
}

/// Why a restored diff tab cannot show what it showed (#76283). The page's empty state says so
/// above its recents and folder chooser, instead of a bare "Open a repository".
public nonisolated struct DiffTabLost: Error, Sendable, Equatable {
    public enum Kind: String, Sendable {
        /// The repository's folder is gone (a removed worktree, a moved checkout).
        case missing
        /// The chat's patch was not kept (too large, or saved by an older build).
        case chatPatch
        /// The repository is on a machine this app no longer knows.
        case machine
        /// The tab came back with no record of what it showed.
        case unknown
    }

    public let kind: Kind
    /// The repository root, or the chat folder's name.
    public let path: String?
    /// The machine's name (``Kind/machine``).
    public let machine: String?

    public init(_ kind: Kind, path: String? = nil, machine: String? = nil) {
        self.kind = kind
        self.path = path
        self.machine = machine
    }

    /// `lost` in the `{pick: true}` config (webviews/src/viewer-empty/ops.ts `DiffLostTab`).
    var json: JSONValue {
        var object: [String: JSONValue] = ["kind": .string(kind.rawValue)]
        if let path { object["path"] = .string(path) }
        if let machine { object["machine"] = .string(machine) }
        return .object(object)
    }
}
