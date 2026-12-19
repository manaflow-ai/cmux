import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// With `SidebarReloadDelta` on, a change in groups' members alone lays out those groups and nothing else
/// (`SidebarListView.spliceDelta`): a chat created, closed or moved inside a group, a member that changed groups, and
/// several such sets shown by one reload (the list held them while the pointer was over the rows or a scroll ran).
/// Each case checks the three things the delta owes: the layout the list shows is the layout `SidebarLayout.make`
/// gives the model's sections, no reload laid out every row, and the rows laid out are the group's, the same in a
/// list of 250 rows as in one of 2,050. Anything else is refused under a counted reason and laid out in full; with
/// the switch off nothing changes (large-session stress, sidebar reload by delta).
@MainActor @Suite(.serialized) struct SidebarReloadDeltaTests {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    static func ws(_ name: String, title: String? = nil) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID("rd-\(name)"), title: title ?? "workspace \(name)")
    }

    /// One machine list: `top` as top-level rows, then group A of `a` and group B of `b`.
    static func sections(top: [SidebarWorkspace], a: [SidebarWorkspace], b: [SidebarWorkspace], nameA: String = "Lane A") -> [SidebarSection] {
        let groupA = SidebarGroup(id: GroupID("rd-a"), name: nameA, color: .green, workspaces: a)
        let groupB = SidebarGroup(id: GroupID("rd-b"), name: "Lane B", color: .blue, workspaces: b)
        return [SidebarSection(kind: .machine(machine), nodes: top.map { .workspace($0) } + [.group(groupA), .group(groupB)])]
    }

    /// What `body` added to the counters the delta is judged by.
    static func counts(_ body: () -> Void) -> [String: Int] {
        _ = SidebarPerfCounters.report(reset: true)
        body()
        return SidebarPerfCounters.report(reset: true).filter {
            ["list_reloads", "list_reloads_full", "list_reloads_delta", "layout_rows", "row_cache_rows"].contains($0.key)
                || ($0.key.hasPrefix("reload_delta_refused@") && $0.value != 0)
        }
    }

    /// A sidebar of `model` shown in a window of its own, its list reloading by delta or not (`delta`), whatever the
    /// environment of this run says (a run of every sidebar suite with the switch on).
    static func show(_ model: SidebarModel, delta: Bool) -> (sidebar: SidebarView, window: NSWindow) {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.list.reloadDelta.isOn = delta
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        window.orderFrontRegardless()
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        return (sidebar, window)
    }

    /// Whether the list shows the layout a full pass gives the model's sections now, with every row cache as that
    /// pass would take it.
    static func showsTheModel(_ sidebar: SidebarView) -> Bool {
        let list = sidebar.list
        let full = SidebarLayout.make(sections: list.listSections, metrics: list.metrics, options: list.options(includeGap: true))
        let listed = list.listSections.flatMap(\.workspaces)
        return list.displayed == full && list.workspaces.count == listed.count && listed.allSatisfy { list.workspaces[$0.id] == $0 }
            && list.listSections.allSatisfy { list.sections[$0.id] == $0 }
    }

    @Test func theDifferenceIsReadFromWhatTheListDrew() throws {
        let top = (0 ..< 3).map { Self.ws("top\($0)") }, a = (0 ..< 6).map { Self.ws("a\($0)") }, b = (0 ..< 4).map { Self.ws("b\($0)") }
        let base = Self.sections(top: top, a: a, b: b)
        let drawn = Dictionary(uniqueKeysWithValues: base.map { ($0.id, $0) })
        func delta(_ next: [SidebarSection]) -> Result<SidebarSectionDelta, SidebarSectionDelta.Refusal> { SidebarSectionDelta.from(drawn, to: next) }

        // The very sections: nothing differs and no node is read.
        let same = try delta(base).get()
        #expect(same.groups.isEmpty && same.sections.isEmpty && same.work == ChangedWindow.Work())

        // One group's members: that group alone, with its members before and after.
        var moved = a
        moved.insert(moved.remove(at: 4), at: 0)
        let one = try delta(Self.sections(top: top, a: moved, b: b)).get()
        #expect(one.groups.map(\.after.id) == [GroupID("rd-a")] && one.sections.count == 1)
        #expect(one.groups.first?.before.workspaces == a && one.groups.first?.after.workspaces == moved)

        // A member that changed groups: both groups.
        let both = try delta(Self.sections(top: top, a: Array(a.dropLast()), b: b + [a[5]])).get()
        #expect(both.groups.map(\.after.id) == [GroupID("rd-a"), GroupID("rd-b")])

        // Anything else is refused by name.
        func refusal(_ next: [SidebarSection]) -> SidebarSectionDelta.Refusal? {
            if case let .failure(why) = delta(next) { why } else { nil }
        }
        #expect(refusal(Self.sections(top: top, a: a, b: b, nameA: "Renamed")) == .groupShell)
        #expect(refusal(Self.sections(top: [top[1], top[0], top[2]], a: a, b: b)) == .topLevel)
        #expect(refusal(Self.sections(top: top + [a[5]], a: Array(a.dropLast()), b: b)) == .topLevel)
        #expect(refusal([]) == .sections)
        var folded = base
        folded[0].isCollapsed.toggle()
        #expect(refusal(folded) == .sectionShell)
    }

    @Test(arguments: [200, 2_000]) func aMemberChangeLaysOutItsGroupAlone(loose: Int) {
        let top = (0 ..< loose).map { Self.ws("top\($0)") }
        var a = (0 ..< 40).map { Self.ws("a\($0)") }, b = (0 ..< 10).map { Self.ws("b\($0)") }
        let model = SidebarModel(sections: Self.sections(top: top, a: a, b: b), activeWorkspaceID: top[0].id)
        let (sidebar, window) = Self.show(model, delta: true)
        defer { window.close() }
        #expect(Self.showsTheModel(sidebar))

        /// Shows `change` and returns its counts: one reload, none in full, and the layout the full pass gives.
        func shown(_ what: String, rows: Int, _ change: () -> Void) {
            let counts = Self.counts {
                change()
                sidebar.renderNow()
            }
            #expect(Self.showsTheModel(sidebar), "\(what): the list shows another layout than the full pass")
            #expect(counts["list_reloads_delta"] == 1 && counts["list_reloads_full"] == 0, "\(what): \(counts)")
            // The group's rows (its header and members), whatever the list holds beside them; no row cache is taken again.
            #expect(counts["layout_rows"] == rows && counts["row_cache_rows"] == 0, "\(what) at \(loose) loose rows: \(counts)")
        }

        a.insert(a.remove(at: 20), at: 0)
        shown("a member moved to the top of its group", rows: 41) { model.setSections(Self.sections(top: top, a: a, b: b)) }
        a.append(Self.ws("new"))
        shown("a member created", rows: 42) { model.setSections(Self.sections(top: top, a: a, b: b)) }
        a.remove(at: 7)
        shown("a member closed", rows: 41) { model.setSections(Self.sections(top: top, a: a, b: b)) }
        // A member's own content, every member in its place: the set is shown as a patch of that row, so the list does
        // not reload at all and no row is laid out by either road (this suite's first run: `list_reloads` 0 at both
        // sizes, where this test had wrongly asked for one delta reload of the group's 41 rows).
        a[3] = Self.ws("a2", title: "another title") // the fourth member, as the moves above left the group
        let patched = Self.counts {
            model.setSections(Self.sections(top: top, a: a, b: b))
            sidebar.renderNow()
        }
        #expect(Self.showsTheModel(sidebar), "a member's own content: the list shows another layout than the full pass")
        #expect(patched["list_reloads"] == 0 && patched["layout_rows"] == 0, "a member's own content at \(loose) loose rows: \(patched)")
        b.append(a.removeLast())
        shown("a member moved to another group", rows: 40 + 12) { model.setSections(Self.sections(top: top, a: a, b: b)) }
        // Three sets before one reload (the list held the first two): the list shows a layout three sets old.
        shown("three sets shown by one reload", rows: 42 + 11) {
            a.append(Self.ws("held0"))
            model.setSections(Self.sections(top: top, a: a, b: b))
            b.removeFirst()
            model.setSections(Self.sections(top: top, a: a, b: b))
            a.insert(Self.ws("held1"), at: 0)
            model.setSections(Self.sections(top: top, a: a, b: b))
        }
    }

    @Test func anythingElseIsRefusedByNameAndLaidOutInFull() {
        let top = (0 ..< 5).map { Self.ws("top\($0)") }
        var a = (0 ..< 8).map { Self.ws("a\($0)") }
        let b = (0 ..< 4).map { Self.ws("b\($0)") }
        let model = SidebarModel(sections: Self.sections(top: top, a: a, b: b), activeWorkspaceID: top[0].id)
        let (sidebar, window) = Self.show(model, delta: true)
        defer { window.close() }

        // The group's name with its members: the group's own values differ.
        a.append(Self.ws("new"))
        var counts = Self.counts {
            model.setSections(Self.sections(top: top, a: a, b: b, nameA: "Renamed"))
            sidebar.renderNow()
        }
        #expect(counts["reload_delta_refused@group_shell"] == 1 && counts["list_reloads_full"] == 1 && counts["list_reloads_delta"] == 0, "\(counts)")
        #expect(Self.showsTheModel(sidebar))

        // A member that left its group for the top level, in two sets the list shows at once.
        counts = Self.counts {
            model.setSections(Self.sections(top: top, a: Array(a.dropLast()), b: b, nameA: "Renamed"))
            model.setSections(Self.sections(top: top + [a[8]], a: Array(a.dropLast()), b: b, nameA: "Renamed"))
            sidebar.renderNow()
        }
        #expect(counts["reload_delta_refused@top_level"] == 1 && counts["list_reloads_full"] == 1, "\(counts)")
        #expect(Self.showsTheModel(sidebar))

        // A reload nothing asked for: only the full layout is known to show what it was asked for.
        counts = Self.counts { sidebar.list.reload(animated: false) }
        #expect(counts["reload_delta_refused@no_change"] == 1 && counts["list_reloads_full"] == 1, "\(counts)")
    }

    @Test func offItChangesNothing() {
        let top = (0 ..< 5).map { Self.ws("top\($0)") }
        var a = (0 ..< 8).map { Self.ws("a\($0)") }
        let b = (0 ..< 4).map { Self.ws("b\($0)") }
        let model = SidebarModel(sections: Self.sections(top: top, a: a, b: b), activeWorkspaceID: top[0].id)
        let (sidebar, window) = Self.show(model, delta: false)
        defer { window.close() }
        a.insert(a.remove(at: 5), at: 0)
        let counts = Self.counts {
            model.setSections(Self.sections(top: top, a: a, b: b))
            sidebar.renderNow()
        }
        #expect(counts["list_reloads_delta"] == 0 && counts["list_reloads_full"] == 1, "\(counts)")
        #expect(counts.keys.allSatisfy { !$0.hasPrefix("reload_delta_refused@") }, "\(counts)")
        #expect(Self.showsTheModel(sidebar))
    }
}
