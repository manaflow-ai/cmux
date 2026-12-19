import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A reload that lays out every row is counted under why (`list_reloads_full`, `reload_full@<reason>` in
/// `debug.sidebar_perf`): the member of a group that moved, the reload nothing asked for, the set the list missed.
/// A change the list splices is no full reload and is counted under none. The counts are how a benchmark run says
/// which changes still cost every row (large-session stress, sidebar reload by delta).
@MainActor @Suite(.serialized) struct SidebarFullReloadReasonTests {
    static let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)

    static func ws(_ name: String, title: String? = nil) -> SidebarWorkspace {
        SidebarWorkspace(id: WorkspaceID("fr-\(name)"), title: title ?? "workspace \(name)")
    }

    /// One machine list: `top` as top-level rows, then one group of `members`.
    static func sections(top: [SidebarWorkspace], members: [SidebarWorkspace], group name: String = "Group") -> [SidebarSection] {
        let group = SidebarGroup(id: GroupID("fr-g"), name: name, color: .green, workspaces: members)
        return [SidebarSection(kind: .machine(machine), nodes: top.map { .workspace($0) } + [.group(group)])]
    }

    /// The full-reload counts `body` added: the total and each reason.
    static func fullReloads(_ body: () -> Void) -> [String: Int] {
        _ = SidebarPerfCounters.report(reset: true)
        body()
        return SidebarPerfCounters.report(reset: true).filter { $0.key == "list_reloads_full" || $0.key.hasPrefix("reload_full@") }
    }

    @Test func aSetIsNamedByWhatItChanged() {
        let top = (0 ..< 3).map { Self.ws("top\($0)") }, members = (0 ..< 6).map { Self.ws("m\($0)") }
        let base = Self.sections(top: top, members: members)
        func kind(_ next: [SidebarSection]) -> SidebarSetShape.Kind { .unmatched(RustSidebarSections.Pair(from: base, to: next)) }

        var moved = members
        moved.insert(moved.remove(at: 4), at: 0)
        #expect(kind(Self.sections(top: top, members: moved)) == .memberMove)
        #expect(kind(Self.sections(top: top, members: members + [Self.ws("new")])) == .memberCreate)
        #expect(kind(Self.sections(top: top, members: Array(members.dropLast()))) == .memberClose)
        #expect(kind(Self.sections(top: top, members: Array(members.dropLast(2)))) == .memberBatch)
        var retitled = members
        retitled[2] = Self.ws("m2", title: "another title")
        #expect(kind(Self.sections(top: top, members: retitled)) == .memberContent)
        #expect(kind(Self.sections(top: top, members: members, group: "Renamed")) == .groupShell)
        // A member that leaves its group for the top level: the group stays where it was.
        #expect(kind(Self.sections(top: top + [members[5]], members: Array(members.dropLast()))) == .memberAndTopLevel)
        // Two top-level rows change places, and a top-level row's own content.
        #expect(kind(Self.sections(top: [top[1], top[0], top[2]], members: members)) == .topLevel)
        #expect(kind(Self.sections(top: [top[0], Self.ws("top1", title: "another title"), top[2]], members: members)) == .contentMovesRow)
        // The group itself closed; another number of sections.
        #expect(kind([SidebarSection(kind: .machine(Self.machine), nodes: top.map { .workspace($0) })]) == .groupNodes)
        #expect(kind([]) == .sectionCount)
    }

    @Test func aFullReloadIsCountedUnderItsReason() {
        _ = NSApplication.shared
        let top = (0 ..< 3).map { Self.ws("top\($0)") }
        var members = (0 ..< 40).map { Self.ws("m\($0)") }
        let model = SidebarModel(sections: Self.sections(top: top, members: members), activeWorkspaceID: top[0].id)
        let window = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 260, height: 600), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        // The list's first reload lays out every row because nothing is shown yet.
        var made: SidebarView?
        let first = Self.fullReloads {
            let sidebar = SidebarView(model: model, design: DesignSettings())
            // What a reload costs without the delta, whatever the environment of this run says (`SidebarReloadDelta`).
            sidebar.list.reloadDelta.isOn = false
            window.contentView = sidebar
            sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
            window.orderFrontRegardless()
            sidebar.renderNow()
            sidebar.layoutSubtreeIfNeeded()
            made = sidebar
        }
        #expect((first["reload_full@first_show"] ?? 0) >= 1, "\(first)")
        guard let sidebar = made else { return }

        // A member moved to the top of its group (a notification's move): no rule takes it, every row is laid out.
        members.insert(members.remove(at: 20), at: 0)
        var counts = Self.fullReloads {
            model.setSections(Self.sections(top: top, members: members))
            sidebar.renderNow()
        }
        #expect(counts["reload_full@member_move"] == 1 && counts["list_reloads_full"] == 1, "\(counts)")

        // A reload with nothing changed since the layout the list shows.
        counts = Self.fullReloads { sidebar.list.reload(animated: false) }
        #expect(counts["reload_full@no_change"] == 1 && counts["list_reloads_full"] == 1, "\(counts)")

        // Two sets before one reload: the list shows neither's start, whatever the last one changed.
        counts = Self.fullReloads {
            model.setSections(Self.sections(top: top, members: members + [Self.ws("new")]))
            model.setSections(Self.sections(top: top, members: members))
            sidebar.renderNow()
        }
        #expect(counts["reload_full@missed_sets.member_close"] == 1 && counts["list_reloads_full"] == 1, "\(counts)")

        // A new top-level row is spliced in: no full reload, no reason.
        counts = Self.fullReloads {
            model.setSections(Self.sections(top: top + [Self.ws("top3")], members: members))
            sidebar.renderNow()
        }
        #expect(counts == ["list_reloads_full": 0], "\(counts)")
    }
}
