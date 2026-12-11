import AppKit
import CmuxNextActions
@testable import CmuxNextDaemonService
@testable import CmuxNextDesign
@testable import CmuxNextTabs
import CmuxNextTestSupport
import QuartzCore
import Testing

/// Creating a tab group defaults to a clearly visible non-grey color (blue first),
/// opens the group editor bubble automatically once the chip renders, and draws an
/// unnamed expanded group chip as a rounded square rather than a circle dot.
@MainActor @Suite(.closesItsWindows, .serialized) struct TabGroupCreateUXTests {
    @Test func defaultNewGroupColorStartsBlueAndSkipsGrey() {
        #expect(TabGroupWrites.defaultNewGroupColor(existing: []) == "blue")
        #expect(TabGroupWrites.defaultNewGroupColor(existing: [nil, "none", "grey"]) == "blue")

        var existing: [String?] = []
        var picked: [String] = []
        for _ in 0 ..< TabGroupWrites.defaultNewGroupColorOrder.count {
            let next = TabGroupWrites.defaultNewGroupColor(existing: existing)
            #expect(next != "grey")
            picked.append(next)
            existing.append(next)
        }
        #expect(picked.first == "blue")
        #expect(Set(picked).count == TabGroupWrites.defaultNewGroupColorOrder.count)
    }

    @Test func opensEditorOnlyForInteractiveUnnamedCreates() {
        #expect(TabGroupWrites.opensEditorOnCreate(invocation: ActionInvocation(origin: .user), name: nil))
        #expect(TabGroupWrites.opensEditorOnCreate(invocation: ActionInvocation(origin: .user), name: ""))
        #expect(!TabGroupWrites.opensEditorOnCreate(invocation: ActionInvocation(origin: .user), name: "Work"))
        #expect(!TabGroupWrites.opensEditorOnCreate(invocation: ActionInvocation(origin: .cli), name: nil))
        var viaSocket = ActionInvocation(origin: .user)
        viaSocket.viaControlSocket = true
        #expect(!TabGroupWrites.opensEditorOnCreate(invocation: viaSocket, name: nil))
        var fromAgent = ActionInvocation(origin: .user)
        fromAgent.callerAgentSession = "agent-1"
        #expect(!TabGroupWrites.opensEditorOnCreate(invocation: fromAgent, name: nil))
    }

    @Test func unnamedExpandedChipDrawsAsRoundedSquare() {
        let chip = TabGroupChipCell(group: TabGroupItem(id: "g", name: "", colorToken: .blue), memberCount: 1)
        chip.scale = 2
        chip.frame = CGRect(x: 0, y: 0, width: chip.slotWidth, height: chip.metrics.tabHeight)

        let pill = chip.pillFrame
        #expect(pill.width == pill.height, "unnamed chip must be a square, got \(pill.size)")
        #expect(pill.width >= 14, "unnamed chip must be clearly visible, got \(pill.width)")
        #expect(chip.pill.cornerCurve == .continuous)
        #expect(chip.pill.cornerRadius > 0)
        #expect(chip.pill.cornerRadius < pill.width / 2, "unnamed chip must be a rounded square, not a circle")
    }

    @Test func openEditorWhenReadyDefersUntilGroupChipSyncs() {
        let tab = TabItem(id: TabID("t1"), title: "New Tab")
        let model = TabStripModel(tabs: [tab], selectedID: tab.id)
        let strip = TabStripView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 500, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        strip.frame = NSRect(x: 0, y: 0, width: 500, height: TabStripView.preferredHeight)
        window.contentView = strip
        window.orderFrontRegardless()
        strip.layoutSubtreeIfNeeded()
        strip.syncFromModel()
        defer {
            strip.groupEditor.closePanel()
            window.closeAfterTest()
        }

        let groupID = TabGroupID("g1")
        groupID.openEditorWhenReady(in: strip)
        #expect(!strip.groupEditor.isVisible, "editor waits until the group chip exists")

        model.groups = [TabGroupItem(id: groupID, name: "", colorToken: .blue)]
        model.tabs = [TabItem(id: tab.id, title: tab.title, groupID: groupID)]
        strip.syncFromModel()

        #expect(strip.groupEditor.shownGroupID == groupID, "editor opens automatically once the chip syncs")
    }

    @Test func openEditorWhenReadyOpensInVerticalTabList() {
        let tab = TabItem(id: TabID("t1"), title: "New Tab")
        let model = TabStripModel(tabs: [tab], selectedID: tab.id)
        let list = VerticalTabListView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 240, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        list.frame = NSRect(x: 0, y: 0, width: 240, height: 320)
        window.contentView = list
        window.orderFrontRegardless()
        list.layoutSubtreeIfNeeded()
        defer {
            list.groupEditor.closePanel()
            window.closeAfterTest()
        }

        let groupID = TabGroupID("g1")
        groupID.openEditorWhenReady(in: list)
        #expect(!list.groupEditor.isVisible)

        model.groups = [TabGroupItem(id: groupID, name: "", colorToken: .blue)]
        model.tabs = [TabItem(id: tab.id, title: tab.title, groupID: groupID)]
        list.modelChanged()

        #expect(list.groupEditor.shownGroupID == groupID)
    }

    @Test func hiddenStripDoesNotArmStaleEditorPopup() {
        let tab = TabItem(id: TabID("t1"), title: "New Tab")
        let model = TabStripModel(tabs: [tab], selectedID: tab.id)
        let strip = TabStripView(model: model)
        let window = NSWindow(contentRect: NSRect(x: 120, y: 120, width: 500, height: 80),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        strip.frame = NSRect(x: 0, y: 0, width: 500, height: TabStripView.preferredHeight)
        strip.isHidden = true
        window.contentView = strip
        window.orderFrontRegardless()
        defer {
            strip.groupEditor.closePanel()
            window.closeAfterTest()
        }

        let groupID = TabGroupID("g1")
        groupID.openEditorWhenReady(in: strip)
        strip.isHidden = false
        model.groups = [TabGroupItem(id: groupID, name: "", colorToken: .blue)]
        model.tabs = [TabItem(id: tab.id, title: tab.title, groupID: groupID)]
        strip.syncFromModel()

        #expect(!strip.groupEditor.isVisible, "a request made while hidden must not pop up later when shown")
    }
}
