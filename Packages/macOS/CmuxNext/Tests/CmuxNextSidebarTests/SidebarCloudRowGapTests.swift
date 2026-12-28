import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CoreGraphics
import Testing

/// In one list, this Mac's rows and a Cloud machine's rows follow each other by the row spacing: no band opens
/// between the last local row and the first Cloud row (Leo 2026-11-01: "this strange dead zone gap that occurs
/// between cloud and non-cloud workspaces"). A Cloud machine's header (#28051) opens only the section spacing every
/// group's header has. Drawn through the real list, so the row views' frames are checked, not
/// only the layout's rows.
@MainActor @Suite(.serialized) struct SidebarCloudRowGapTests {
    private static func machine(_ name: String, kind: SidebarMachine.Kind, status: SidebarMachine.Status = .connected,
                                _ ids: [String]) -> SidebarSection {
        let id: MachineID = kind == .local ? .local : MachineID(name)
        return SidebarSection(kind: .machine(SidebarMachine(id: id, name: name, kind: kind, status: status)),
                              nodes: ids.map { .workspace(SidebarWorkspace(id: WorkspaceID($0), machineID: id, title: "workspace-\($0)")) })
    }

    /// The drawn workspace rows and section headers, top to bottom, with their frames in the list.
    private static func drawnRows(_ sections: [SidebarSection], selected: String? = nil) -> [(key: SidebarRowKey, frame: NSRect)] {
        let model = SidebarModel(sections: sections, activeWorkspaceID: selected.map { WorkspaceID($0) })
        let sidebar = SidebarView(model: model, design: DesignSettings())
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 600)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        sidebar.list.reload(animated: false)
        let rows = sidebar.list.rowViews.compactMap { key, view -> (key: SidebarRowKey, frame: NSRect)? in
            guard key.isWorkspace || key.isSectionHeader, !view.isHidden, view.alphaValue > 0 else { return nil }
            return (key, view.frame)
        }
        return rows.sorted { $0.frame.minY < $1.frame.minY }
    }

    /// Every drawn row starts the same distance under the one above it as the two local rows do; a Cloud machine's
    /// header, as any group's header, the section spacing more (#28051).
    private static func expectEvenPitch(_ sections: [SidebarSection], selected: String? = nil, _ label: String,
                                        sourceLocation: SourceLocation = #_sourceLocation) {
        let rows = drawnRows(sections, selected: selected)
        let keys = rows.map(\.key)
        #expect(Set(keys).count == keys.count, "\(label): a key drew twice: \(keys)", sourceLocation: sourceLocation)
        guard rows.count >= 3 else {
            Issue.record("\(label): drew \(rows.count) rows", sourceLocation: sourceLocation)
            return
        }
        let rowSpacing = rows[1].frame.minY - rows[0].frame.maxY
        for (above, below) in zip(rows, rows.dropFirst()) {
            let gap = below.frame.minY - above.frame.maxY
            let spacing = rowSpacing + (below.key.isSectionHeader ? SidebarLayoutMetrics.standard.sectionSpacing : 0)
            #expect(abs(gap - spacing) < 0.5, "\(label): \(below.key) starts \(gap - spacing) pt late under \(above.key)",
                    sourceLocation: sourceLocation)
        }
    }

    @Test func aCloudRowFollowsTheLastLocalRowByTheRowSpacing() {
        let sections = [Self.machine("This Mac", kind: .local, ["1l", "2"]), Self.machine("sr2-tunnel-probe", kind: .cloud, ["1"])]
        Self.expectEvenPitch(sections, selected: "2", "one Cloud machine")
    }

    /// Cloud machines made from one image list its workspace ids again (Leo's capture: two "workspace-1" tabs).
    @Test func cloudMachinesSharingAWorkspaceIDLeaveNoBand() {
        let sections = [Self.machine("This Mac", kind: .local, ["1l", "2"]),
                        Self.machine("sr2-tunnel-a", kind: .cloud, ["1"]),
                        Self.machine("sr2-tunnel-b", kind: .cloud, ["1"]),
                        Self.machine("sr2-tunnel-c", kind: .cloud, ["3"])]
        Self.expectEvenPitch(sections, selected: "2", "cloned Cloud machines")
    }

    /// A Cloud machine that lists a workspace id this Mac lists too draws only this Mac's row.
    @Test func aCloudCopyOfALocalWorkspaceLeavesNoBand() {
        let sections = [Self.machine("This Mac", kind: .local, ["1l", "2"]),
                        Self.machine("sr2-tunnel-a", kind: .cloud, ["2", "1"])]
        Self.expectEvenPitch(sections, selected: "2", "a Cloud copy of a local id")
    }

    @Test func classicHeaderFoldsVisibleWorkspacesDuringConnection() {
        let id = MachineID("classic")
        let machine = SidebarMachine(id: id, name: "Classic VM", kind: .cloud, status: .connecting)
        let section = SidebarSection(kind: .machine(machine.classicHeader(status: "connecting")),
                                     nodes: Self.machine("classic", kind: .cloud, ["remote"]).nodes)
        let model = SidebarModel(sections: [section], activeWorkspaceID: WorkspaceID("remote"))
        let send = ClassicCloudSidebarActions(model: model).classicIntentHandler(fallback: { model.apply($0) }) { _, _ in
            Issue.record("Folding a populated machine must not open a connection")
        }
        send(.toggleCollapse(.section(section.id)))
        #expect(model.section(section.id)?.isCollapsed == true)
        #expect(!Self.drawnRows(model.sections).contains { $0.key.isWorkspace })
        send(.toggleCollapse(.section(section.id)))
        #expect(model.section(section.id)?.isCollapsed == false)
        #expect(Self.drawnRows(model.sections).contains { $0.key.isWorkspace })
    }

    @Test func anOfflineClassicMachineKeepsItsEntryPointInOneList() {
        var machine = SidebarMachine(id: MachineID("classic"), name: "Classic VM", kind: .cloud, status: .offline)
        machine.isClassicCloud = true
        let classic = SidebarSection(kind: .machine(machine), nodes: [])
        let ordinary = Self.machine("other", kind: .cloud, status: .offline, [])
        let keys = Self.drawnRows([Self.machine("This Mac", kind: .local, ["1"]), ordinary, classic]).map(\.key)
        #expect(keys.contains(.section(classic.id)))
        #expect(!keys.contains(.section(ordinary.id)))
        var options = SidebarLayoutOptions()
        options.grouping.by = .recents
        let recents = SidebarLayout.make(sections: [ordinary, classic], metrics: .standard, options: options)
        #expect(recents.row(for: .section(classic.id)) != nil)
        #expect(machine.screenAction == nil)
        let snapshot = SidebarSnapshot(sections: [ordinary, classic], profiles: [], activeProfileID: nil)
        #expect(snapshot.sections.compactMap(\.machineID) == ["other"])
    }

    /// A Classic machine this Mac has not connected to says Classic's own state, never that it is down.
    @Test func aClassicMachineNotYetOpenedIsNotShownAsDown() {
        let machine = SidebarMachine(id: MachineID("classic"), name: "Classic VM", kind: .cloud, status: .offline)
        #expect(machine.classicHeader(status: "ready").isUnopened)
        #expect(machine.classicHeader(status: "paused").status == .paused)
        #expect(machine.classicHeader(status: "failed").status == .failed)
        #expect(!machine.classicHeader(status: "connecting").isUnopened)
    }

    /// A Cloud machine with no workspace, between this Mac and one that has some, takes no room.
    @Test func anEmptyCloudMachineBetweenLeavesNoBand() {
        for status: SidebarMachine.Status in [.connected, .connecting, .paused, .disconnected, .failed] {
            let sections = [Self.machine("This Mac", kind: .local, ["1l", "2"]),
                            Self.machine("sr2-tunnel-empty", kind: .cloud, status: status, []),
                            Self.machine("sr2-tunnel-probe", kind: .cloud, ["1"])]
            Self.expectEvenPitch(sections, selected: "2", "an empty \(status) Cloud machine")
        }
    }

    /// A Cloud machine that is not connected yet draws its rows at the same pitch.
    @Test func aCloudMachineInAnyStateLeavesNoBand() {
        for status: SidebarMachine.Status in [.connecting, .reconnecting, .paused, .disconnected, .failed, .unreachable] {
            let sections = [Self.machine("This Mac", kind: .local, ["1l", "2"]),
                            Self.machine("sr2-tunnel-probe", kind: .cloud, status: status, ["1"])]
            Self.expectEvenPitch(sections, selected: "2", "a \(status) Cloud machine")
        }
    }
}

extension SidebarRowKey {
    var isWorkspace: Bool { if case .workspace = self { true } else { false } }
    var isSectionHeader: Bool { if case .section = self { true } else { false } }
}
