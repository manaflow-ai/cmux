import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct SidebarWorkspaceProviderTests {
    private func section(_ id: String, _ kind: SidebarMachine.Kind, shortcuts: Bool = false) -> SidebarSection {
        var machine = SidebarMachine(id: MachineID(id), name: id, kind: kind)
        machine.showsWorkspaceShortcuts = shortcuts
        return SidebarSection(kind: .machine(machine), nodes: [])
    }

    @Test func emptyPoolHasItsOwnCreationHeaderWithoutEditingLocalPreferences() {
        let local = section("local", .local)
        let cloud = section("pool", .cloud, shortcuts: true)
        let model = SidebarModel(sections: [local, cloud])
        model.groupsByComputer = false
        model.showsLocalMachine = false
        let options = model.listOptions()
        let layout = SidebarLayout.make(sections: model.sections, metrics: .standard, options: options)
        #expect(layout.rows.contains { $0.key == .section(cloud.id) })
        #expect(!options.flattensMachines)
        #expect(!model.groupsByComputer && !model.showsLocalMachine)
        let ordinary = SidebarModel(sections: [local, section("regular", .cloud)])
        ordinary.groupsByComputer = false
        #expect(ordinary.listOptions().flattensMachines)
    }

    @Test func twoSeparatePressTargetsAndNoDesktopWhenHeaderIsReused() throws {
        let provider = section("pool", .cloud, shortcuts: true)
        let header = SectionHeaderRowView(key: .section(provider.id))
        var choices = [SidebarModel.WorkspaceStart]()
        header.onWorkspaceStart = { choices.append($0) }
        func configure(_ section: SidebarSection, width: CGFloat) {
            header.frame = NSRect(x: 0, y: 0, width: width, height: 28)
            header.configure(section, row: SidebarRow(key: .section(section.id), y: 0, height: 28,
                section: section.id, siblingIndex: 0, isLastInGroup: true, isCollapsed: false, childCount: 0))
            header.layoutSubtreeIfNeeded()
        }
        for width in [CGFloat(160), 220, 360] {
            configure(provider, width: width)
            let controls = header.interactiveSubviews.compactMap { $0 as? SidebarIconButton }
            try #require(controls.count == 2)
            #expect(header.screenAction == nil)
            #expect(controls.map(\.label) == [Strings.newCloudTerminal, Strings.newCloudChat])
            #expect(controls.allSatisfy { !$0.isHidden && !$0.frame.isEmpty && header.bounds.contains($0.frame) })
            #expect(!controls[0].frame.intersects(controls[1].frame))
            for button in controls { _ = button.accessibilityPerformPress() }
        }
        #expect(choices == [.terminal, .chat, .terminal, .chat, .terminal, .chat])
        configure(section("pool", .cloud), width: 220)
        #expect(header.screenAction != nil)
        #expect(header.interactiveSubviews.contains { $0 === header.screenButton })
    }
}
