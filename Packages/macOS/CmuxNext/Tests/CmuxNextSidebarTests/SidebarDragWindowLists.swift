import CoreGraphics
@testable import CmuxNextSidebar

/// The lists the drag window tests answer over (`SidebarGroupDragSlotsTests`, `SidebarDocDragGeometryWindowTests`):
/// loose workspaces, groups of none to nine members (open or collapsed, a few with a subgroup under them), the same
/// at every run.
@MainActor struct SidebarDragWindowLists {
    /// A seeded generator, so a failure names a list that can be made again.
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            var z = state
            z ^= z >> 33
            z = z &* 0xff51_afd7_ed55_8ccd
            z ^= z >> 33
            return z
        }
    }

    var random: Seeded

    init(seed: UInt64) { random = Seeded(state: seed) }

    /// A layout of about `count` workspace rows in one machine section.
    mutating func layout(_ count: Int) -> SidebarLayout {
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        var nodes: [SidebarNode] = []
        var made = 0
        while made < count {
            defer { made += 1 }
            if Int.random(in: 0..<3, using: &random) == 0 {
                nodes.append(.workspace(SidebarWorkspace(id: WorkspaceID("w\(made)"), title: "w\(made)")))
                continue
            }
            let members = Int.random(in: 0...9, using: &random)
            var group = SidebarGroup(id: GroupID("g\(made)"), name: "g\(made)", color: .green,
                                     workspaces: (0..<members).map { SidebarWorkspace(id: WorkspaceID("w\(made)-\($0)"), title: "m\($0)") })
            group.isCollapsed = Int.random(in: 0..<5, using: &random) == 0
            nodes.append(.group(group))
            if Int.random(in: 0..<4, using: &random) == 0 {
                var child = SidebarGroup(id: GroupID("g\(made)c"), name: "g\(made)c", color: .purple,
                                         workspaces: (0..<Int.random(in: 1...3, using: &random)).map {
                                             SidebarWorkspace(id: WorkspaceID("w\(made)c-\($0)"), title: "c\($0)")
                                         })
                child.parent = group.id
                child.depth = 1
                nodes.append(.group(child))
            }
            made += members
        }
        return SidebarLayout.make(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], metrics: .standard,
                                  options: SidebarLayoutOptions())
    }

    /// A number that depends on `text` alone (no per-process hash seed).
    static func salt(_ text: String, _ start: Int) -> Int {
        text.unicodeScalars.reduce(start) { ($0 &* 31 &+ Int($1.value)) % 1_000_003 }
    }
}
