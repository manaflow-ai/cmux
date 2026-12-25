import Foundation
import CmuxNextCompat

/// The skeleton of a set of sections the `sidebar_sections` op reads (cmux-layout-reducer `sidebar_sections.rs`):
/// each shell and each node as an exact-equality key, a loose workspace node with its id. Only the sections that
/// differ carry nodes, and of those only the nodes of their changed window (``ChangedWindow``): an unchanged pair goes
/// as two equal empty stubs, and one new row in a list of 15,000 goes as that one node. The op answers node indices
/// in the window; `Pair.whole` counts them in the whole section (the nodes before the window). The request grows with
/// the changed rows, not with every row (the splice path stays constant as workspaces grow, cmuxterm-hq#13493).
nonisolated struct RustSidebarSections: Encodable {
    struct Section: Encodable, Equatable { var id: String; var key: String; var nodes: [Node] = [] }

    /// A loose workspace (`{"workspace":{id,key}}`), or any other node as an item (`{"item":{id,key}}`): the rules
    /// only ask whether a node is a loose workspace and whether two nodes are equal. Encoding skips the nil one.
    struct Node: Encodable, Equatable {
        struct Body: Encodable, Equatable { var id: String; var key: String }
        var workspace: Body?, item: Body?
    }

    /// How one section of a set differs from the section before it: its shell, and the window of its nodes.
    struct Change: Equatable {
        var sameShell: Bool
        var window: ChangedWindow
        var oldCount: Int, newCount: Int
        /// Nothing differs: the shell and every node.
        var isSame: Bool { sameShell && window.isEmpty(old: oldCount, new: newCount) }

        init(_ old: SidebarSection, _ new: SidebarSection, work: inout ChangedWindow.Work) {
            var (before, after) = (old, new)
            (before.nodes, after.nodes) = ([], [])
            sameShell = before == after
            window = ChangedWindow.of(old.nodes, new.nodes, work: &work)
            (oldCount, newCount) = (old.nodes.count, new.nodes.count)
        }
    }

    var old: [Section], new: [Section]

    /// The request over `old` and `new` (one count), each pair's difference in `changes`; equal values get equal
    /// keys. A node is found under its id and compared (``ExactKeys``), never hashed by its whole value, and only a
    /// window's nodes are read; the few shells are keyed by a dictionary.
    init(old: [SidebarSection], new: [SidebarSection], changes: [Change]) {
        var nodeKeys = ExactKeys<SidebarNode>(), shellKeys: [SidebarSection: Int] = [:]
        func shellKey(_ shell: SidebarSection) -> String {
            let key = shellKeys[shell] ?? shellKeys.count
            shellKeys[shell] = key
            return String(key)
        }
        func skeleton(_ section: SidebarSection, _ window: ChangedWindow) -> Section {
            var shell = section
            shell.nodes = []
            let range = window.range(in: section.nodes.count)
            SidebarPerfCounters.add(.nodesEncoded, range.count)
            return Section(id: "", key: shellKey(shell), nodes: section.nodes[range].map { node in
                let key = String(nodeKeys.key(node))
                if case let .workspace(ws) = node { return Node(workspace: .init(id: ws.id.rawValue, key: key)) }
                return Node(item: .init(id: "", key: key))
            })
        }
        let stub = Section(id: "", key: "same")
        // Old before new per section, so equal values get equal keys in the order the rules read them.
        let pairs = zip(zip(old, new), changes).map { pair, change in
            change.isSame ? (stub, stub) : (skeleton(pair.0, change.window), skeleton(pair.1, change.window))
        }
        (self.old, self.new) = (pairs.map(\.0), pairs.map(\.1))
    }

    /// Replies (`Place`, `Edit`: generated from cmux-layout-reducer, swift_ffi/sidebar.json).
    struct Move: Decodable { var removal: RustSectionsPlace; var insertion: RustSectionsPlace }
    struct Edits: Decodable { var edits: [RustSectionsEdit] }

    /// One set of the sections, old and new, with how each section differs (`changes`, found once: every reader of
    /// the set asks it, none compares the rows again) and its request body (`{"old":…,"new":…}`) made at the first op
    /// that asks: `SidebarModel.setSections` asks up to four ops of one set and builds its skeleton once.
    final class Pair {
        let old: [SidebarSection], new: [SidebarSection]
        init(from old: [SidebarSection], to new: [SidebarSection]) { (self.old, self.new) = (old, new) }

        /// Each section pair's difference; nil when the two sets list another number of sections.
        private(set) lazy var changes: [Change]? = {
            guard old.count == new.count else { return nil }
            var work = ChangedWindow.Work()
            let changes = zip(old, new).map { Change($0, $1, work: &work) }
            SidebarPerfCounters.add(.nodesScanned, work.copies)
            SidebarPerfCounters.add(.nodesCompared, work.compared)
            self.work = work
            return changes
        }()
        /// What finding `changes` read (tests count it).
        private(set) var work = ChangedWindow.Work()

        /// Whether the two sets are equal: every shell and every node.
        var isSame: Bool { changes?.allSatisfy(\.isSame) ?? false }

        private(set) lazy var body: Data? = changes.flatMap { changes in
            isSame ? nil : try? JSONCoders.encode(RustSidebarSections(old: old, new: new, changes: changes))
        }

        /// A node index the op answered for section `section` (an index in its window), counted in the whole section.
        func whole(_ node: Int, in section: Int) -> Int {
            node + (changes.flatMap { $0.indices.contains(section) ? $0[section].window.prefix : nil } ?? 0)
        }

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
