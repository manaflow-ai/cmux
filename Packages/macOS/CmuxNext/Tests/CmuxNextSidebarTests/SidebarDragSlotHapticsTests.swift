import AppKit
@testable import CmuxNextDesign
@testable import CmuxNextSidebar
import Testing

/// A held sidebar drag ticks the trackpad once per new drop slot (`SidebarDragSlot`, fed by every drag look):
/// `.alignment` past a row at the same depth, `.levelChange` into or out of a group, onto a row, between the
/// list and a block, into the pin band or an empty section's zone. No drop shown (a refused place): no slot.
@MainActor
struct SidebarDragSlotHapticsTests {
    private let section = SectionID.pinned
    private let group = GroupID("g")

    private func slot(_ target: DropTarget? = nil, block: SidebarBlockGap? = nil, groupSlot: Int? = nil,
                      pin: SidebarDragSlot.PinSlot? = nil, zone: String? = nil) -> SidebarDragSlot? {
        SidebarDragSlot(target: target, block: block, groupSlot: groupSlot, pin: pin, zone: zone)
    }

    @Test func noDropShownIsNoSlot() {
        #expect(slot() == nil)
        #expect(slot(zone: "empty") == nil, "a zone alone shows no drop")
    }

    @Test func aMovePastARowIsAnAlignmentTick() throws {
        let a = try #require(slot(.position(DropPosition(section: section, index: 1))))
        let b = try #require(slot(.position(DropPosition(section: section, index: 2))))
        #expect(a != b)
        #expect(SidebarDragSlot.pattern(a, b) == .alignment)
        let inGroupA = try #require(slot(.position(DropPosition(section: section, group: group, index: 0))))
        let inGroupB = try #require(slot(.position(DropPosition(section: section, group: group, index: 1))))
        #expect(SidebarDragSlot.pattern(inGroupA, inGroupB) == .alignment)
        let tileA = try #require(slot(block: SidebarBlockGap(section: "pinned", index: 0)))
        let tileB = try #require(slot(block: SidebarBlockGap(section: "pinned", index: 1)))
        #expect(SidebarDragSlot.pattern(tileA, tileB) == .alignment, "a pinned tile past its neighbour")
        let pinA = try #require(slot(.position(DropPosition(section: section, index: 1)),
                                     pin: SidebarDragSlot.PinSlot(section: LayoutSectionID("pinned"), index: 0)))
        let pinB = try #require(slot(.position(DropPosition(section: section, index: 1)),
                                     pin: SidebarDragSlot.PinSlot(section: LayoutSectionID("pinned"), index: 1)))
        #expect(SidebarDragSlot.pattern(pinA, pinB) == .alignment, "moving across slots inside the same pin section")
        #expect(SidebarDragSlot.pattern(try #require(slot(groupSlot: 0)), try #require(slot(groupSlot: 1))) == .alignment)
    }

    @Test func aChangeOfDepthOrSurfaceIsALevelChange() throws {
        let top = try #require(slot(.position(DropPosition(section: section, index: 1))))
        let inGroup = try #require(slot(.position(DropPosition(section: section, group: group, index: 0))))
        let into = try #require(slot(.intoGroup(group)))
        let block = try #require(slot(block: SidebarBlockGap(section: "pinned", index: 0)))
        let pin = try #require(slot(.position(DropPosition(section: section, index: 1)),
                                    pin: SidebarDragSlot.PinSlot(section: LayoutSectionID("pinned"), index: 0)))
        let otherPin = try #require(slot(.position(DropPosition(section: section, index: 1)),
                                         pin: SidebarDragSlot.PinSlot(section: LayoutSectionID("custom"), index: 0)))
        let zone = try #require(slot(.position(DropPosition(section: section, index: 1)), zone: "empty"))
        for (a, b) in [(top, inGroup), (inGroup, into), (top, block), (top, pin), (pin, otherPin), (top, zone)] {
            #expect(SidebarDragSlot.pattern(a, b) == .levelChange)
            #expect(SidebarDragSlot.pattern(b, a) == .levelChange)
        }
    }

    @Test func aDragTicksOncePerNewSlotThroughTheSharedRule() throws {
        var played: [NSHapticFeedbackManager.FeedbackPattern] = []
        var haptics = DragReorderHaptics<SidebarDragSlot>(pattern: SidebarDragSlot.pattern) { played.append($0) }
        let origin = slot(.position(DropPosition(section: section, index: 0)))
        haptics.update(origin) // the lift's look
        haptics.update(origin) // a look again with nothing moved (an autoscroll, a zone pass)
        haptics.update(slot(.position(DropPosition(section: section, index: 1))))
        haptics.update(slot()) // a refused place keeps the last gap: no tick
        haptics.update(slot(.position(DropPosition(section: section, index: 1))))
        haptics.update(slot(.intoGroup(group)))
        #expect(played == [.alignment, .levelChange])
    }
}
