import AppKit
@testable import CmuxNextSidebar
import Testing

/// The bench's trackpad fling is a trackpad's own sequence: the finger's began, changed and ended, then momentum that
/// begins, slows each event and ends, every scroll toward the list's end; the events carry those phases.
@MainActor
struct ListBenchTrackpadTests {
    @Test func aFlingIsTheFingerThenMomentumThatSlowsAndEnds() throws {
        let script = ListBenchTrackpad.script(flings: 1)
        let parts = script.compactMap { $0?.part }
        #expect(parts.first == .began)
        let ended = try #require(parts.firstIndex(of: .ended))
        #expect(parts[1..<ended].allSatisfy { $0 == .changed })
        #expect(parts[ended + 1] == .momentumBegan)
        #expect(parts.last == .momentumEnded)
        let momentum = script.compactMap { $0 }.filter { $0.part == .momentum }.map { -$0.delta }
        #expect(momentum.count > 50, "momentum runs out over about a second: \(momentum.count) events")
        #expect(zip(momentum.dropFirst(), momentum).allSatisfy { $0 <= $1 }, "momentum never speeds up")
        #expect(script.compactMap { $0 }.allSatisfy { $0.delta <= 0 }, "every event scrolls toward the end")
        let travel = -script.compactMap { $0?.delta }.reduce(0, +)
        #expect(travel > 1_000 && travel < 3_000, "\(travel) px")
    }

    @Test func anEventCarriesItsScrollAndMomentumPhases() throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 200), styleMask: [.titled],
                              backing: .buffered, defer: true)
        defer { window.close() }
        let finger = try #require(ListBenchTrackpad.make(.init(part: .changed, delta: -40), in: window))
        #expect(finger.type == .scrollWheel && finger.hasPreciseScrollingDeltas)
        #expect(finger.phase == .changed && finger.momentumPhase == [])
        #expect(finger.scrollingDeltaY < 0)
        let coast = try #require(ListBenchTrackpad.make(.init(part: .momentum, delta: -12), in: window))
        #expect(coast.phase == [] && coast.momentumPhase == .changed)
    }
}
