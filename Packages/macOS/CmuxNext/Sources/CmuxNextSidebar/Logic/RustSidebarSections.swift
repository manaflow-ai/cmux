import Foundation

/// The skeleton of a set of sections the `sidebar_sections` op reads (cmux-layout-reducer `sidebar_sections.rs`):
/// each shell and each node as an exact-equality key, a loose workspace node with its id. Only the sections that
/// differ carry their nodes; an unchanged pair goes as two equal empty stubs, so the request grows with the changed
/// rows, not with every row (the splice path stays constant as workspaces grow, cmuxterm-hq#13493).
nonisolated struct RustSidebarSections: Encodable {
    struct Section: Encodable, Equatable { var id: String; var key: String; var nodes: [Node] = [] }

    /// A loose workspace (`{"workspace":{id,key}}`), or any other node as an item (`{"item":{id,key}}`): the rules
    /// only ask whether a node is a loose workspace and whether two nodes are equal. Encoding skips the nil one.
    struct Node: Encodable, Equatable {
        struct Body: Encodable, Equatable { var id: String; var key: String }
        var workspace: Body?, item: Body?
    }

    var old: [Section], new: [Section]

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
                if case let .workspace(ws) = node { Node(workspace: .init(id: ws.id.rawValue, key: nodeKey(node))) }
                else { Node(item: .init(id: "", key: nodeKey(node))) }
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

    /// Replies (`Place`, `Edit`: generated from cmux-layout-reducer, swift_ffi/sidebar.json).
    struct Move: Decodable { var removal: RustSectionsPlace; var insertion: RustSectionsPlace }
    struct Edits: Decodable { var edits: [RustSectionsEdit] }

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
