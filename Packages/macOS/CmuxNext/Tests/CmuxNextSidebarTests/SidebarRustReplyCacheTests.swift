import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// Leo, 2026-11-29: "man what the fuck is happening with cmux everything is lagging to absolute fucking bits". A
/// relayout of the list asks Rust again only for the lists and machines that changed: his 729-machine NIGHTLY spent 63
/// of its 162 list-relayout samples encoding every list's folds and every machine to JSON on each pass.
@MainActor struct SidebarRustReplyCacheTests {
    private static func sections(_ count: Int, done changed: Int? = nil, status: SidebarMachine.Status = .connected) -> [SidebarSection] {
        (0..<count).map { index in
            let machine = SidebarMachine(id: MachineID("rr-m\(index)"), name: "mac \(index)", kind: .cloud,
                                         status: index == changed ? status : .connected)
            let rows = (0..<2).map { row in
                var ws = SidebarWorkspace(id: WorkspaceID("rr-\(index)-\(row)"), title: "workspace \(index)-\(row)")
                if row == 1 || (index == changed && row == 0) { ws.taskStatus = .done }
                return SidebarNode.workspace(ws)
            }
            return SidebarSection(kind: .machine(machine), nodes: rows)
        }
    }

    @Test func aRelayoutForOneChangedListAsksRustOnlyForThatList() {
        let model = SidebarModel(sections: Self.sections(650))
        model.foldsDone = true // a Done row moves into its list's fold, so marking one changes that list's rule
        let options = model.listOptions()
        let first = SidebarLayout.make(sections: model.sections, metrics: .standard, options: options)
        let asked = model.listRules.calls
        #expect(asked > 0, "the first layout asked no fold rule")

        // The same lists again: every fold comes from the cache, and the layout is the same.
        let again = SidebarLayout.make(sections: model.sections, metrics: .standard, options: model.listOptions())
        #expect(model.listRules.calls == asked, "an unchanged relayout asked \(model.listRules.calls - asked) fold rules")
        #expect(again == first)

        // One list's row marked Done: one fold asked, and the layout matches one made with no cache at all.
        let changed = Self.sections(650, done: 7)
        let marked = SidebarLayout.make(sections: changed, metrics: .standard, options: model.listOptions())
        #expect((asked + 1...asked + 2).contains(model.listRules.calls), "a one-list change asked \(model.listRules.calls - asked) fold rules")
        var uncached = model.listOptions()
        (uncached.listRules, uncached.rowContents) = (RustReplyCache(), RowContentCache())
        #expect(marked == SidebarLayout.make(sections: changed, metrics: .standard, options: uncached))
    }

    @Test func theMachineMarksAreAskedOncePerChangeOfTheMachines() {
        let model = SidebarModel(sections: Self.sections(650))
        let first = model.listOptions()
        #expect(model.machineMarks.calls == 1)
        for _ in 0..<20 { _ = model.listOptions() }
        #expect(model.machineMarks.calls == 1, "20 unchanged passes asked \(model.machineMarks.calls - 1) more times")
        #expect(model.listOptions().cloudMachines == first.cloudMachines)

        // A machine goes unreachable: asked again, and its marks match a model that never cached any.
        model.sections = Self.sections(650, status: .unreachable, changing: 3)
        let after = model.listOptions()
        #expect(model.machineMarks.calls == 2)
        let fresh = SidebarModel(sections: Self.sections(650, status: .unreachable, changing: 3)).listOptions()
        #expect(after.machineStatusLabels == fresh.machineStatusLabels)
        #expect(after.machines == fresh.machines)
        #expect(after.cloudMachines == fresh.cloudMachines)
    }
}

private extension SidebarRustReplyCacheTests {
    static func sections(_ count: Int, status: SidebarMachine.Status, changing index: Int) -> [SidebarSection] {
        sections(count, done: nil).enumerated().map { at, section in
            guard at == index, var machine = section.machine else { return section }
            machine.status = status
            return SidebarSection(kind: .machine(machine), nodes: section.nodes)
        }
    }
}
