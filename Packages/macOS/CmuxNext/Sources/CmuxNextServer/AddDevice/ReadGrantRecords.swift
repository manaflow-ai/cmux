public import Foundation

/// One ask acpmux recorded for the person at this Mac (`machine_read_grant.rs`): another of their
/// machines (a Cloud VM, say) wanted to read a folder here no read grant covers, or a call it made
/// touched credentials or startup files, which only the person here may allow.
public nonisolated struct ReadGrantAsk: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        /// Allow makes a read grant of ``folder`` for the asking machine.
        case read
        /// Allow lets that one call run once.
        case owner
    }

    public let id: String
    public let kind: Kind
    /// The asking machine's hub id.
    public let machine: String
    /// Its name, when the hub's book had one.
    public let name: String?
    public let action: String
    /// The folder a read ask would grant; an owner ask's first path.
    public let folder: String
    /// An owner ask's paths.
    public let paths: [String]
    /// Unix seconds of the newest call that asked.
    public let at: Double

    public init(id: String, kind: Kind, machine: String, name: String?, action: String, folder: String, paths: [String] = [], at: Double) {
        self.id = id
        self.kind = kind
        self.machine = machine
        self.name = name
        self.action = action
        self.folder = folder
        self.paths = paths
        self.at = at
    }

    /// One entry of `_acpmux/read_grants_get`'s `asks`; nil when it is not one.
    public static func parse(_ json: [String: Any]) -> ReadGrantAsk? {
        guard let id = json["id"] as? String, let kind = (json["kind"] as? String).flatMap(Kind.init(rawValue:)),
              let machine = json["machine"] as? String, let action = json["action"] as? String,
              let folder = json["folder"] as? String else { return nil }
        return ReadGrantAsk(id: id, kind: kind, machine: machine, name: json["name"] as? String, action: action, folder: folder,
                            paths: json["paths"] as? [String] ?? [], at: (json["at"] as? NSNumber)?.doubleValue ?? 0)
    }

    /// Who asked, as the card names it.
    public var who: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? machine }
}

/// How far an Allow on a read ask reaches (`_acpmux/read_grant_answer`'s `scope`, `read-grants-scope-v1`):
/// the asked folder and everything under it, or every read that machine makes on this Mac. Owner
/// asks (credentials, startup files) are never covered by either: they ask each time.
public enum ReadGrantScope: String, Sendable {
    case folder
    case all
}

/// One standing read grant (`_acpmux/read_grants_get`'s `grants`): what another of the person's
/// machines reads here without asking. Settings > Devices > Folder Access lists them, each removable.
public nonisolated struct ReadGrantEntry: Equatable, Sendable, Identifiable {
    public let id: String
    /// The machine's hub id.
    public let machine: String
    public let name: String?
    /// The folder the grant covers, with everything under it; the root for an all-reads grant.
    public let folder: String
    /// Every read that machine makes, not one folder.
    public let all: Bool

    public init(id: String, machine: String, name: String?, folder: String, all: Bool) {
        self.id = id
        self.machine = machine
        self.name = name
        self.folder = folder
        self.all = all
    }

    /// One entry of `_acpmux/read_grants_get`'s `grants`; nil when it is not one.
    public static func parse(_ json: [String: Any]) -> ReadGrantEntry? {
        guard let id = json["id"] as? String, let machine = json["machine"] as? String, let folder = json["folder"] as? String
        else { return nil }
        return ReadGrantEntry(id: id, machine: machine, name: json["name"] as? String, folder: folder, all: json["all"] as? Bool ?? false)
    }

    /// The machine, as the list names it.
    public var who: String { name.flatMap { $0.isEmpty ? nil : $0 } ?? machine }
}
