import Foundation

/// The skeleton of a set of sections the `sidebar_sections` op reads (cmux-layout-reducer `sidebar_sections.rs`):
/// each shell and each node as an exact-equality key, a loose workspace node with its id. Only the sections that
/// differ carry their nodes; an unchanged pair goes as two equal empty stubs, so the request grows with the changed
/// rows, not with every row (the splice path stays constant as workspaces grow, cmuxterm-hq#13493).
nonisolated struct RustSidebarSections: Encodable {
    struct Section: Encodable, Equatable {
        var id: String
        var key: String
        var nodes: [Node] = []
    }

    /// A loose workspace (`{"workspace":{id,key}}`), or any other node as an item (`{"item":{id,key}}`): the rules
    /// only ask whether a node is a loose workspace and whether two nodes are equal.
    struct Node: Encodable, Equatable {
        var workspace: String?
        var key: String

        private enum CodingKeys: String, CodingKey { case workspace, item }
        private struct Body: Encodable { var id: String; var key: String }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            if let workspace { try container.encode(Body(id: workspace, key: key), forKey: .workspace) }
            else { try container.encode(Body(id: "", key: key), forKey: .item) }
        }
    }

    var old: [Section]
    var new: [Section]

    /// The request for `op` over `old` and `new`; equal values get equal keys (a dictionary on `==`, no hash compare).
    init(old: [SidebarSection], new: [SidebarSection]) {
        var nodeKeys: [SidebarNode: Int] = [:], shellKeys: [SidebarSection: Int] = [:]
        func nodeKey(_ node: SidebarNode) -> String {
            if let key = nodeKeys[node] { return String(key) }
            nodeKeys[node] = nodeKeys.count
            return String(nodeKeys.count - 1)
        }
        func skeleton(_ section: SidebarSection) -> Section {
            var shell = section
            shell.nodes = []
            let key = shellKeys[shell] ?? shellKeys.count
            shellKeys[shell] = key
            return Section(id: "", key: String(key), nodes: section.nodes.map { node in
                if case let .workspace(ws) = node { Node(workspace: ws.id.rawValue, key: nodeKey(node)) }
                else { Node(workspace: nil, key: nodeKey(node)) }
            })
        }
        let stub = Section(id: "", key: "same")
        (self.old, self.new) = ([], [])
        for (before, after) in zip(old, new) {
            let same = before == after
            self.old.append(same ? stub : skeleton(before))
            self.new.append(same ? stub : skeleton(after))
        }
    }

    struct Place: Decodable { var section: Int; var node: Int }
    struct Move: Decodable { var removal: Place; var insertion: Place }
    struct Edits: Decodable { struct Edit: Decodable { var section: Int; var removed: [Int]; var inserted: [Int] }; var edits: [Edit] }

    /// One set of the sections, old and new, with its request body (`{"old":…,"new":…}`) made at the first op that
    /// asks: `SidebarModel.setSections` asks up to four ops of one set and builds its skeleton once.
    final class Pair {
        let old: [SidebarSection], new: [SidebarSection]
        init(from old: [SidebarSection], to new: [SidebarSection]) { (self.old, self.new) = (old, new) }
        private(set) lazy var body: Data? = old.count == new.count && old != new
            ? try? JSONEncoder().encode(RustSidebarSections(old: old, new: new)) : nil

        /// The op's answer over sections of one count with at least one changed; nil otherwise, for a null answer or
        /// for a refused call (no call for a set that changed nothing).
        func call<Reply: Decodable>(_ op: String, as: Reply.Type) -> Reply? {
            guard let body else { return nil }
            // `{"op":"…",` and the body without its opening brace.
            let request = Data("{\"op\":\"\(op)\",".utf8) + body.dropFirst()
            return RustSidebarClient.call("sidebar_sections", json: request, as: Reply?.self) ?? nil
        }
    }
}
