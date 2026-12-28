public import CmuxNextDaemon
public import Foundation

/// The machine a Files tree shows. It is looked up at each use, since a relaunched tab can be drawn before its machine
/// registers: until then the tree lists, reads and writes nothing, never this Mac's folder of that path.
public final class MachineFileTree {
    public typealias Machine = (daemon: DaemonService, link: AgentPaneGitLink, name: String)
    public let id: String
    /// Whether the machine ever listed a folder of the tree.
    public private(set) var hasListed = false
    private let find: (String) -> Machine?

    public init(id: String, find: @escaping (String) -> Machine?) {
        self.id = id
        self.find = find
    }

    /// Nil while the app does not know it.
    public var daemon: DaemonService? { find(id)?.daemon }
    public var files: RemoteFilePageFiles? { find(id).map { RemoteFilePageFiles(client: $0.link, machine: $0.name, noFollow: true) } }

    /// ``AgentPaneGitLink/listFiles(in:)`` on the machine.
    public func list(_ folder: URL) async -> Data? {
        let list = await find(id)?.link.listFiles(in: folder)
        if list != nil { hasListed = true }
        return list
    }

    public func reachesThroughLink(_ path: String) async -> Bool { await find(id)?.link.reachesThroughLink(path) ?? true }
}

extension AgentPaneGitLink {
    /// `git.files.list` of `folder`, nil without an answer.
    public func listFiles(in folder: URL) async -> Data? { try? await read("git.files.list", params: ["path": .string(folder.path)]) }
}
