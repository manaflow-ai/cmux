import AppKit
@testable import CmuxNextActions
import Testing

@MainActor
struct ActionRegistryContextMenuPassTests {
    @Test func foldersLastMovesFoldersToEndAndCollapsesAdjacentSeparators() {
        let copy = NSMenuItem(title: "Copy", action: nil, keyEquivalent: "")
        let folder = NSMenuItem(title: "Developer Tools", action: nil, keyEquivalent: "")
        folder.identifier = NSUserInterfaceItemIdentifier(ContextMenuLayout.folderKeyPrefix + "dev")
        let paste = NSMenuItem(title: "Paste", action: nil, keyEquivalent: "")

        let arranged = ActionRegistry.foldersLast([
            .separator(),
            copy,
            .separator(),
            folder,
            .separator(),
            paste,
            .separator(),
        ])
        #expect(arranged.count == 5)
        #expect(arranged[0] === copy)
        #expect(arranged[1].isSeparatorItem)
        #expect(arranged[2] === paste)
        #expect(arranged[3].isSeparatorItem)
        #expect(arranged[4] === folder)

        // When no folders exist, input items are returned unchanged.
        let plain = [copy, paste]
        #expect(ActionRegistry.foldersLast(plain).map(\.title) == ["Copy", "Paste"])
    }

    @Test func styleV2StripsMixedGroupIconsAndPreservesUniformGroupIcons() {
        let registry = ActionRegistry(catalog: [])
        let icon = NSImage(size: NSSize(width: 14, height: 14))

        // Group 1: mixed (one icon, one without) -> both lose icons.
        let a = NSMenuItem(title: "A", action: nil, keyEquivalent: "")
        a.image = icon
        let b = NSMenuItem(title: "B", action: nil, keyEquivalent: "")

        // Group 2: uniform (all have icons) -> icons preserved.
        let c = NSMenuItem(title: "C", action: nil, keyEquivalent: "")
        c.image = icon
        let d = NSMenuItem(title: "D", action: nil, keyEquivalent: "")
        d.image = icon

        let styled = registry.styleV2([a, b, .separator(), .separator(), c, d])
        #expect(styled.count == 5)
        #expect(styled[0] === a && a.image == nil)
        #expect(styled[1] === b && b.image == nil)
        #expect(styled[2].isSeparatorItem)
        #expect(styled[3] === c && c.image === icon)
        #expect(styled[4] === d && d.image === icon)
    }
}
