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

    /// The request for `op` over `old` and `new`; equal values get equal keys. A node is found under its id and
    /// compared (``ExactKeys``), never hashed by its whole value; the few shells are keyed by a dictionary.
    init(old: [SidebarSection], new: [SidebarSection]) {
        var nodeKeys = ExactKeys<SidebarNode>(), shellKeys: [SidebarSection: Int] = [:]
        func shellKey(_ shell: SidebarSection) -> String {
            let key = shellKeys[shell] ?? shellKeys.count
            shellKeys[shell] = key
            return String(key)
        }
        func skeleton(_ section: SidebarSection) -> Section {
            var shell = section
            shell.nodes = []
            return Section(id: "", key: shellKey(shell), nodes: section.nodes.map { node in
                let key = String(nodeKeys.key(node))
                if case let .workspace(ws) = node { return Node(workspace: .init(id: ws.id.rawValue, key: key)) }
                return Node(item: .init(id: "", key: key))
            })
        }
        let stub = Section(id: "", key: "same")
        // Old before new per section, so equal values get equal keys in the order the rules read them.
        let pairs = zip(old, new).map { $0 == $1 ? (stub, stub) : (skeleton($0), skeleton($1)) }
        (self.old, self.new) = (pairs.map(\.0), pairs.map(\.1))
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
