import AppKit
@testable import CmuxNextApp
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Testing

/// cmux#65795: the Chief row needed two clicks or more. A row takes the first click (`acceptsFirstMouse` is true),
/// but a press on its title went to the title, a `ChromeLabel` (since 2297c2d89fb5 swapped the `NSTextField` for it),
/// and a press on its house icon to the icon: neither took the first mouse, so in a window that was not key the press
/// only made the window key. Every point of the row's pill now reaches a view that takes the first click, and one
/// press on the title opens the row.
@MainActor
@Suite(.closesItsWindows) struct SidebarItemFirstClickTests {
    static let home = LayoutItemID("itm_home")

    /// The Chief (Home) row as the sidebar's top band shows it, in a window that is not key (a test window never is).
    func chiefRow(_ style: SidebarItemRowView.Style) throws -> (NSWindow, SidebarItemRowView) {
        let item = LayoutItem(id: Self.home, ref: SidebarLayoutDocument.homeRef)
        let layout = SidebarLayoutDocument(sections: [LayoutSection(id: LayoutSectionID("sec_top"), region: .top, items: [item])])
        let info = try #require(SidebarBridge.itemInfo(for: layout, registered: { _ in true }, homeUnread: 3)[item.id])
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 240, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let row = SidebarItemRowView(frame: NSRect(x: 0, y: 10, width: 228, height: style == .builtIn ? 30 : 52))
        window.contentView?.addSubview(row)
        row.configure(info, style: style)
        row.activatesOnPress = true
        row.layoutSubtreeIfNeeded()
        return (window, row)
    }

    func press(at windowPoint: NSPoint, in window: NSWindow, _ type: NSEvent.EventType) -> NSEvent? {
        NSEvent.mouseEvent(with: type, location: windowPoint, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)
    }

    @Test(arguments: [SidebarItemRowView.Style.builtIn, .list, .tile, .chip])
    func everyPointOfThePillTakesTheFirstClick(_ style: SidebarItemRowView.Style) throws {
        let (window, row) = try chiefRow(style)
        defer { window.close() }
        let frameView = try #require(window.contentView?.superview)
        let pill = row.pill.frame
        var refused: [String] = []
        for x in stride(from: pill.minX + 1, to: pill.maxX, by: 3) {
            for y in stride(from: pill.minY + 1, to: pill.maxY, by: 3) {
                let windowPoint = row.convert(NSPoint(x: x, y: y), to: nil)
                guard let hit = frameView.hitTest(frameView.convert(windowPoint, from: nil)), hit.isDescendant(of: row),
                      !(hit is NSButton) else { continue }
                if !hit.acceptsFirstMouse(for: press(at: windowPoint, in: window, .leftMouseDown)) {
                    refused.append("\(type(of: hit)) at (\(Int(x)), \(Int(y)))")
                }
            }
        }
        #expect(refused.isEmpty, "\(style): a press here only makes the window key: \(refused.prefix(6))")
    }

    @Test func onePressOnTheTitleOpensTheRow() throws {
        let (window, row) = try chiefRow(.builtIn)
        defer { window.close() }
        window.orderFrontRegardless() // AppKit delivers no press to a window off screen
        #expect(!window.isKeyWindow)
        var opened = 0
        row.onPress = { opened += 1 }
        let center = row.convert(NSPoint(x: row.title.frame.midX, y: row.title.frame.midY), to: nil)
        #expect(window.contentView?.superview?.hitTest(window.contentView!.superview!.convert(center, from: nil)) === row,
                "a press on the title is the row's")
        if let down = press(at: center, in: window, .leftMouseDown) { window.sendEvent(down) }
        if let up = press(at: center, in: window, .leftMouseUp) { window.sendEvent(up) }
        #expect(opened == 1, "one click opens the Chief row")
    }

    @Test func aLabelTakesTheFirstClickAsTheFieldItReplacedDid() {
        #expect(NSTextField(labelWithString: "Chief").acceptsFirstMouse(for: nil))
        #expect(ChromeLabel(labelWithString: "Chief").acceptsFirstMouse(for: nil))
    }
}
