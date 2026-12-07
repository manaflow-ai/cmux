@testable import CmuxNextSidebar
import Foundation
import Testing

/// The keys of the sections skeleton (`RustSidebarSections.init`), counted: it gave each row a key through a
/// dictionary keyed by the row's whole value, so one changed row in a list hashed every row of the list, old and new,
/// with all its strings (83 to 91 ms stalls in a 1,451-workspace session). ``ExactKeys`` finds a row under its id
/// and compares it: no row is hashed by its value, and the keys are the same numbers.
@Suite struct SidebarSectionsSkeletonKeyTests {
    /// Counts the hashes and compares of the values it is shared by.
    private nonisolated final class Counts: @unchecked Sendable {
        var hashes = 0, compares = 0
    }

    /// A row stand-in whose whole-value hash and `==` are counted.
    private nonisolated struct Probe: Identifiable, Hashable {
        let id: Int
        var text: String
        let counts: Counts

        static func == (lhs: Probe, rhs: Probe) -> Bool {
            lhs.counts.compares += 1
            return lhs.id == rhs.id && lhs.text == rhs.text
        }

        func hash(into hasher: inout Hasher) {
            counts.hashes += 1
            hasher.combine(id)
            hasher.combine(text)
        }
    }

    /// The keys as the skeleton made them before: a dictionary keyed by the whole value.
    private nonisolated static func dictionaryKeys<Value: Hashable>(_ values: [Value]) -> [Int] {
        var keys: [Value: Int] = [:]
        return values.map { value in
            let key = keys[value] ?? keys.count
            keys[value] = key
            return key
        }
    }

    private nonisolated static func exactKeys<Value: Identifiable & Equatable>(_ values: [Value]) -> [Int] {
        var keys = ExactKeys<Value>()
        return values.map { keys.key($0) }
    }

    /// One row of `rows` changed: no row is hashed by its value, each new row is compared with the old row of its
    /// id once, and the keys are the dictionary's.
    @Test(arguments: [200, 2_000])
    func oneChangedRowHashesNoRowByItsValue(rows: Int) {
        let before = Counts(), after = Counts()
        func values(_ counts: Counts) -> [Probe] {
            let old = (0..<rows).map { Probe(id: $0, text: "row \($0)", counts: counts) }
            var new = old
            new[rows / 2].text = "changed"
            return old + new
        }
        let reference = Self.dictionaryKeys(values(before))
        let keys = Self.exactKeys(values(after))
        print("skeleton-keys rows=\(rows) value_hashes before=\(before.hashes) after=\(after.hashes) compares before=\(before.compares) after=\(after.compares)")
        #expect(keys == reference, "the keys differ from the dictionary's")
        #expect(before.hashes >= 2 * rows, "fixture: the dictionary hashed \(before.hashes) values of \(2 * rows)")
        #expect(after.hashes == 0, "\(after.hashes) rows were hashed by their whole value")
        #expect(after.compares == rows, "\(after.compares) compares for \(rows) rows with one changed")
    }

    /// Equal values share a key and unequal values under one id do not, in first-seen order: a row listed twice, a
    /// row that changed and changed back.
    @Test func equalValuesShareAKeyAndUnequalOnesDoNot() {
        let counts = Counts()
        let a = Probe(id: 1, text: "a", counts: counts), b = Probe(id: 2, text: "b", counts: counts)
        var changed = a
        changed.text = "a2"
        let values = [a, b, a, changed, b, a, changed]
        #expect(Self.exactKeys(values) == [0, 1, 0, 2, 1, 0, 2])
        #expect(Self.exactKeys(values) == Self.dictionaryKeys(values))
    }

    private nonisolated static func row(_ index: Int, title: String? = nil) -> SidebarNode {
        .workspace(SidebarWorkspace(id: WorkspaceID("ws-\(index)"), title: title ?? "workspace \(index)", directory: "/tmp/\(index)"))
    }

    /// The request as it was made before (a dictionary keyed by each node's whole value), for the same sections.
    private nonisolated static func referenceRequest(old: [SidebarSection], new: [SidebarSection]) -> RustSidebarSections {
        var nodeKeys: [SidebarNode: Int] = [:], shellKeys: [SidebarSection: Int] = [:]
        func key<Value: Hashable>(_ value: Value, _ keys: inout [Value: Int]) -> String {
            let key = keys[value] ?? keys.count
            keys[value] = key
            return String(key)
        }
        func skeleton(_ section: SidebarSection) -> RustSidebarSections.Section {
            var shell = section
            shell.nodes = []
            return .init(id: "", key: key(shell, &shellKeys), nodes: section.nodes.map { node in
                if case let .workspace(ws) = node { return .init(workspace: .init(id: ws.id.rawValue, key: key(node, &nodeKeys))) }
                return .init(item: .init(id: "", key: key(node, &nodeKeys)))
            })
        }
        let stub = RustSidebarSections.Section(id: "", key: "same")
        let pairs = zip(old, new).map { $0 == $1 ? (stub, stub) : (skeleton($0), skeleton($1)) }
        var request = RustSidebarSections(old: [], new: [])
        (request.old, request.new) = (pairs.map(\.0), pairs.map(\.1))
        return request
    }

    /// The request the `sidebar_sections` op reads is the one the dictionary gave, for real rows: one row renamed, a
    /// row moved, a row removed and one added, and a row listed in two sections.
    @Test(arguments: [200, 2_000])
    func theRequestIsTheOneTheDictionaryGave(rows: Int) throws {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let nodes = (0..<rows).map { Self.row($0) }
        let old = [SidebarSection(kind: .pinned, nodes: [nodes[3], nodes[7]]), SidebarSection(kind: .machine(machine), nodes: nodes)]
        var renamed = nodes
        renamed[rows / 2] = Self.row(rows / 2, title: "renamed")
        var moved = nodes
        moved.swapAt(1, rows - 2)
        var replaced = nodes
        replaced.remove(at: 5)
        replaced.append(Self.row(rows))
        let cases: [(String, [SidebarSection])] = [
            ("renamed", [old[0], SidebarSection(kind: .machine(machine), nodes: renamed)]),
            ("moved", [old[0], SidebarSection(kind: .machine(machine), nodes: moved)]),
            ("replaced", [old[0], SidebarSection(kind: .machine(machine), nodes: replaced)]),
            ("pinned", [SidebarSection(kind: .pinned, nodes: [nodes[7], renamed[rows / 2], nodes[3]]), SidebarSection(kind: .machine(machine), nodes: renamed)]),
        ]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for (name, new) in cases {
            let made = try encoder.encode(RustSidebarSections(old: old, new: new))
            let reference = try encoder.encode(Self.referenceRequest(old: old, new: new))
            #expect(made == reference, "\(name): the request differs from the dictionary's")
            #expect(RustSidebarSections(old: old, new: new).new.contains { !$0.nodes.isEmpty }, "fixture: \(name) changed no section")
        }
    }
}
