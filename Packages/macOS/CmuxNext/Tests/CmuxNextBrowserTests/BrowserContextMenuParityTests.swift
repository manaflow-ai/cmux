import AppKit
import Foundation
import Testing
@testable import CmuxNextBrowser

/// Chrome's page menu as Chromium's model sends it: hidden rows, extension
/// icons and the cost of a right-click.
@Suite struct BrowserContextMenuParityTests {
    /// Chromium's hidden rows (an extension item with `visible: false`) and
    /// submenus with no visible child are not shown, as in Chrome.
    @Test func hiddenRowsAreDropped() {
        let json = """
        [{"id": 33000, "label": "&Back", "type": "command", "visible": true},
         {"id": 0, "type": "separator"},
         {"id": 49000, "label": "Hidden", "type": "command", "visible": false},
         {"id": 49001, "label": "Ext", "type": "submenu", "items": [{"id": 49002, "label": "Gone", "visible": false}]},
         {"id": 0, "type": "separator"},
         {"id": 49003, "label": "Group", "type": "submenu", "items": [
            {"id": 49004, "label": "A", "type": "check", "checked": true},
            {"id": 49005, "label": "B", "visible": false},
            {"id": 0, "type": "separator"},
            {"id": 49006, "label": "R", "type": "radio", "checked": false}]},
         {"id": 50162, "label": "I&nspect"}]
        """
        let items = BrowserContextMenuItem.decodeList(json)
        #expect(items.map(\.id) == [33000, 0, 49003, 50162])
        #expect(items[0].title == "Back")
        #expect(items[2].children.map(\.id) == [49004, 0, 49006])
        #expect(items[2].children.map(\.kind) == [.check, .separator, .radio])
        #expect(items[2].children[0].isChecked)
    }

    /// The shim's `visible` flag reaches the icon pass: a hidden extension row
    /// (`chrome.contextMenus.update(id, {visible: false})`) is not shown and
    /// does not take an extension's icon from the row that is shown.
    @Test func hiddenExtensionRowsTakeNoIcon() {
        let json = """
        [{"id": 49000, "label": "1Password", "type": "command", "visible": false},
         {"id": 49001, "label": "Bitwarden", "type": "command", "visible": true}]
        """
        let icons = BrowserExtensionMenuIcons(sources: [BrowserExtensionMenuIconsTests.onePassword, BrowserExtensionMenuIconsTests.bitwarden])
        let items = icons.annotate(BrowserContextMenuItem.decodeList(json))
        #expect(items.map(\.id) == [49001])
        #expect(items[0].extensionID == BrowserExtensionMenuIconsTests.bitwarden.id)
    }

    /// The work a right-click adds stays far below a frame: decoding a
    /// 60-row menu with three extensions, matching their icons and making
    /// the menu items (images cached after the first menu).
    @Test @MainActor func aMenuWithExtensionsOpensFast() throws {
        let rows: [String] = (0..<50).map { #"{"id": \#(33000 + $0), "label": "Row \#($0)"}"# } + [
            #"{"id": 49000, "label": "1Password", "type": "submenu", "items": [{"id": 49001, "label": "Fill"}, {"id": 49002, "label": "Save"}]}"#,
            #"{"id": 49003, "label": "Bitwarden", "type": "submenu", "items": [{"id": 49004, "label": "Fill"}]}"#,
            #"{"id": 49005, "label": "Save to Pocket"}"#,
        ]
        let json = "[" + rows.joined(separator: ",") + "]"
        let icons = BrowserExtensionMenuIcons(sources: [
            BrowserExtensionMenuIconsTests.onePassword, BrowserExtensionMenuIconsTests.bitwarden, BrowserExtensionMenuIconsTests.pocket,
        ])
        let builder = BrowserContextMenuBuilder()
        func open() -> [NSMenuItem] {
            let items = icons.annotate(BrowserContextMenuItem.decodeList(json))
            return builder.items(for: BrowserContextMenuRequest(items: items, target: BrowserContextMenuTarget(), location: .zero) { _ in })
        }
        #expect(open().count == 53)
        let clock = ContinuousClock()
        var times: [Duration] = []
        for _ in 0..<20 { times.append(clock.measure { _ = open() }) }
        let median = times.sorted()[times.count / 2]
        #expect(median < .milliseconds(4), "median \(median)")
    }
}
