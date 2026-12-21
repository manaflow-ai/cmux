import AppKit
import CmuxNextIcons
@testable import CmuxNextTabs
import CmuxNextTestSupport
import Testing

/// A Cloud tab (chat or terminal) draws a small cloud in the trailing badge slot where other remote tabs show their
/// machine's name: never the lease's name ("lease-lease…", #45952), and never at the left (Leo 2026-11-22, #50106);
/// the cloud is the mark (Austin 2026-11-22, cmux#51000: "we can show the cloud icon in the tab tho for sure").
/// Read from the strip as drawn.
@MainActor @Suite(.serialized, .closesItsWindows) struct CloudChatTabBadgeTests {
    static let lease = "lease-lease-7f3a9c"

    static func item(cloud: Bool) -> TabItem {
        var item = TabItem(id: TabID("t"), title: "Fix the login flow")
        item.setMachineBadge(lease, name: lease, cloud: cloud)
        return item
    }

    static func cell(_ item: TabItem) throws -> (TabCell, () -> Void) {
        let strip = TabStripView(model: TabStripModel(tabs: [item], selectedID: item.id))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: TabStripView.preferredHeight), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = strip
        window.orderFrontRegardless()
        strip.layoutSubtreeIfNeeded()
        return (try #require(strip.cells[item.id]), { window.closeAfterTest() })
    }

    @Test func aCloudTabShowsTheCloudNotItsLease() {
        let item = Self.item(cloud: true)
        #expect(item.machineBadgeIcon == .cloud)
        #expect(item.machineBadge == Strings.cloudMachineBadge)
        #expect(item.machineBadge?.contains("lease") == false)
        // The machine's color pick still colors it.
        #expect(item.machineName == Self.lease)
    }

    /// An SSH or other remote tab draws a computer, not its truncated name ("macbook-", cmux#76980); the name stays
    /// its text for VoiceOver and its hover card, and the machine's color pick still colors it.
    @Test func nonCloudRemoteTabsShowAComputerNamedInTheHoverCard() {
        let item = Self.item(cloud: false)
        #expect(item.machineBadge == Self.lease)
        #expect(item.machineBadgeIcon == .machineRemote)
        #expect(item.machineName == Self.lease)
        #expect(TabHoverCardLines.machineName(item) == Strings.axOnMachine(Self.lease))
    }

    @Test func aLocalChatGetsNoBadge() {
        var item = TabItem(id: TabID("t"), title: "Local chat")
        item.setMachineBadge(nil, name: nil, cloud: true)
        #expect(item.machineBadge == nil)
        #expect(item.machineBadgeIcon == nil)
    }

    @Test func theStripDrawsTheCloudGlyphAndNoWord() throws {
        let (cell, close) = try Self.cell(Self.item(cloud: true))
        defer { close() }
        #expect(cell.machineIconLayer != nil, "no cloud glyph drawn")
        #expect(cell.machineLayer == nil, "the word still draws")
    }

    /// Since cmux#79014 the strip draws an SSH or other remote machine as a computer glyph, not its truncated
    /// name as text (``nonCloudRemoteTabsShowAComputerNamedInTheHoverCard``): the name stays the badge's text
    /// for VoiceOver and the hover card.
    @Test func theStripDrawsARemoteMachineAsAComputerNotItsName() throws {
        let item = Self.item(cloud: false)
        let (cell, close) = try Self.cell(item)
        defer { close() }
        #expect(cell.machineIconLayer != nil, "no computer glyph drawn")
        #expect(cell.machineLayer == nil, "the machine's name still draws as text")
        #expect(item.machineBadge == Self.lease)
    }

    /// A Cloud machine's desktop tab draws the cloud like a Cloud chat, not the word "Cloud"
    /// (https://github.com/manaflow-ai/cmux/issues/66910), unless it already names a machine.
    @Test func aCloudDesktopTabDrawsTheCloud() throws {
        var item = TabItem(id: TabID("t"), title: "Desktop")
        item.setCloudBadgeIfUnbadged()
        #expect(item.machineBadge == Strings.cloudMachineBadge && item.machineBadgeIcon == .cloud)
        let (cell, close) = try Self.cell(item)
        defer { close() }
        #expect(cell.machineLayer == nil, "the tab drew the word Cloud")
        #expect(cell.machineIconLayer != nil)
        var named = Self.item(cloud: false)
        named.setCloudBadgeIfUnbadged()
        #expect(named.machineBadge == Self.lease)
    }

    @Test func theCellSwapsBetweenTheLeaseAndTheCloud() throws {
        let item = Self.item(cloud: false)
        let strip = TabStripView(model: TabStripModel(tabs: [item], selectedID: item.id))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: TabStripView.preferredHeight), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        window.contentView = strip
        window.orderFrontRegardless()
        strip.layoutSubtreeIfNeeded()
        let cell = try #require(strip.cells[item.id])
        cell.update(item: Self.item(cloud: true))
        #expect(cell.machineIconLayer != nil)
        #expect(cell.machineLayer == nil)
        cell.update(item: Self.item(cloud: false))
        // Back to the remote machine: its computer glyph (cmux#79014), never the lease's name as text.
        #expect(cell.machineIconLayer != nil)
        #expect(cell.machineLayer == nil)
    }
}
