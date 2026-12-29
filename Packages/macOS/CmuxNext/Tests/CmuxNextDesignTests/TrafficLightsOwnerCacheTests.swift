import AppKit
@testable import CmuxNextDesign
import Testing

@MainActor
@Suite(.closesItsWindows) struct TrafficLightsOwnerCacheTests {
    @Test func ownerCachesPlacementAndRawStyleMaskAndRestMatchesSteadyState() throws {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 320),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer { window.close() }

        let owner = TrafficLightsOwner.of(window)
        let firstOffsets = owner.offsets(for: window.styleMask)
        #expect(owner.cachedRawStyleMask == window.styleMask.rawValue)
        let secondOffsets = owner.offsets(for: window.styleMask)
        #expect(firstOffsets == secondOffsets)

        let p1 = owner.placement(centerY: 21.5, buttonHeight: 14, nativeHeight: 32, scale: 2)
        let cachedKey = try #require(owner.cachedPlacement?.key)
        #expect(cachedKey == TrafficLightsOwner.PlacementKey(centerY: 21.5, buttonHeight: 14, nativeHeight: 32, scale: 2))
        let p2 = owner.placement(centerY: 21.5, buttonHeight: 14, nativeHeight: 32, scale: 2)
        #expect(p1 == p2)

        // Changing centerY invalidates the per-window placement cache.
        let p3 = owner.placement(centerY: 26.5, buttonHeight: 14, nativeHeight: 32, scale: 2)
        #expect(owner.cachedPlacement?.key.centerY == 26.5)
        #expect(p3 != p1)

        // Applying traffic lights populates zero-alloc Rest and keeps it equal across steady-state reads.
        TrafficLightsLine.apply(in: window, centerY: 21.5)
        let restAfterApply = try #require(owner.rest)
        let restNow = try #require(TrafficLightsOwner.Rest(in: window))
        #expect(restAfterApply == restNow)
    }
}
