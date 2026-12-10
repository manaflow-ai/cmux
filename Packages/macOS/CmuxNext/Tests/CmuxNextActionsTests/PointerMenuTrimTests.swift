import AppKit
@testable import CmuxNextActions
import Testing

@MainActor
struct PointerMenuTrimTests {
    private static let tabTrimmed: Set<ActionID> = [
        "terminal.keep", "palette.toggleTabUnread",
        "palette.toggleFullWidthTab", "tab.muteOtherAudio", "agentChat.toggleNotificationMute",
        "hibernateTab", "wakeTab", "neverHibernateSite", "cloudMove", "cloudBringBack",
        "browser.resetPinnedTab", "tab.screenshot",
    ]

    private static let paneTrimmed: Set<ActionID> = [
        "newPaneAutoLayout", "triggerFlash", "palette.swapWithSession", "toggleCanvasLayout", "palette.newSimulatorPane",
        "remote.openTerminalHere", "column.moveLeft", "column.moveRight", "column.center", "column.widthOneThird",
        "column.widthHalf", "column.widthTwoThirds", "column.widthFull", "column.dock", "column.undock", "column.float",
        "column.dockLeft", "column.dockRight", "column.dockTop", "column.dockBottom",
    ]

    @Test func theTabMenuDropsFourteenLongTailRows() throws {
        let catalog = ContextMenuCatalog.shared
        let shown = Set(catalog.referencedIDs(catalog.entries(for: .tab)))
        #expect(shown.isDisjoint(with: Self.tabTrimmed))
        // Menu Redesign: curated top-level tab actions only (no More ▸ dumpster, no Copy ▸ IDs, no 12-direction Move ▸).
        // Screen Sharing (macScreen.open) is also palette-only (#76644).
        var retained: Set<ActionID> = [
            "newTab.toRight", "duplicateTab", "reloadTab", "renameTab",
            "palette.toggleTabPin", "toggleTabAudioMute",
            "tabGroup.create", "tabGroup.addTab", "tabGroup.removeTab", "tab.moveToNewWindow",
            "palette.copySurfaceLink",
            "closeTab", "closeOtherTabsInPane", "closeTabsToRight",
        ]
        if ActionCatalog.all.contains(where: { $0.id == "terminal.connectedDevices" }) {
            retained.insert("terminal.connectedDevices")
        }
        #expect(shown == retained)
        for id in Self.tabTrimmed {
            let descriptor = try #require(ActionCatalog.all.first { $0.id == id })
            #expect(!descriptor.surfacePlan.contextMenus.contains { $0.context == .tab })
            if descriptor.surfacePlan.contextMenus.isEmpty {
                #expect(descriptor.surfacePlan.contextMenuExemption == .pointerMenuTrim, "\(id)")
            }
        }
        // Shared commands retain their agent chat pointer surface.
        for (context, id): (ActionMenuContext, ActionID) in [(.agentChat, "home.messageAbout"),
                                                            (.agentChat, "cloudMove"), (.agentChat, "cloudBringBack")] {
            #expect(catalog.referencedIDs(catalog.entries(for: context)).contains(id))
        }
    }

    @Test func thePaneMenuKeepsCommonAndConditionalActionsAndExemptsTheLongTail() throws {
        let catalog = ContextMenuCatalog.shared
        let shown = Set(catalog.referencedIDs(catalog.entries(for: .pane)))
        // Menu Redesign: 7 everyday pane rows (no 40-row New ▸ matrix, no Split ▸, no More ▸ dumpster).
        let retained: Set<ActionID> = [
            "splitRight", "splitDown", "toggleSplitZoom", "equalizeSplits", "renamePane", "palette.copyPaneLink", "closePane",
        ]
        #expect(shown == retained)
        for id in Self.paneTrimmed {
            let descriptor = try #require(ActionCatalog.all.first { $0.id == id })
            #expect(descriptor.isPaletteVisible, "\(id)")
            #expect(descriptor.surfacePlan.contextMenus.isEmpty, "\(id)")
            #expect(descriptor.surfacePlan.contextMenuExemption == .pointerMenuTrim, "\(id)")
        }
    }
}
