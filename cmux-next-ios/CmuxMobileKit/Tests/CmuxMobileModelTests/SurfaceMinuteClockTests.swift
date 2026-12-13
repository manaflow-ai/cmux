import Foundation
import Observation
import Testing
@testable import CmuxMobileModel

/// A surface's minute clock (the Workspaces list's) moves only while the surface shows. The
/// list read the shared clock, and in a tab that was not selected it rebuilt its rows on every
/// minute mark, inside a frame of the Chief conversation on screen (2026-12-12: 17 to 19 ms of
/// main thread on the iOS 27.2 simulator, one late frame a minute).
@MainActor
@Suite struct SurfaceMinuteClockTests {
    private static let start = Date(timeIntervalSince1970: 1_000_000)

    /// Whether anything that read `surface.now` is told to redraw while `change` runs.
    private func redraws(_ surface: SurfaceMinuteClock, during change: () -> Void) -> Bool {
        let told = Told()
        withObservationTracking { _ = surface.now } onChange: { told.value = true }
        change()
        return told.value
    }

    private final class Told: @unchecked Sendable { var value = false }

    @Test func aTickRedrawsNothingOfASurfaceThatIsNotShowing() {
        let clock = MinuteClock(now: Self.start, ticking: false)
        let surface = SurfaceMinuteClock(following: clock)
        #expect(!surface.isShowing)
        let redrew = redraws(surface) {
            clock.tick(at: Self.start.addingTimeInterval(60))
            clock.tick(at: Self.start.addingTimeInterval(120))
        }
        #expect(!redrew, "a hidden list's rows were rebuilt by the minute tick")
        #expect(surface.now == Self.start)
    }

    @Test func aSurfaceThatShowsFollowsEachTick() {
        let clock = MinuteClock(now: Self.start, ticking: false)
        let surface = SurfaceMinuteClock(following: clock)
        surface.setShowing(true, by: "list")
        let redrew = redraws(surface) { clock.tick(at: Self.start.addingTimeInterval(60)) }
        #expect(redrew)
        #expect(surface.now == Self.start.addingTimeInterval(60))
    }

    @Test func shownAgainItReadsTheClockAtOnce() {
        let clock = MinuteClock(now: Self.start, ticking: false)
        let surface = SurfaceMinuteClock(following: clock)
        surface.setShowing(true, by: "list")
        surface.setShowing(false, by: "list")
        clock.tick(at: Self.start.addingTimeInterval(300))
        #expect(surface.now == Self.start)
        let redrew = redraws(surface) { surface.setShowing(true, by: "list") }
        #expect(redrew, "the times a list shows on return are the clock's, not those it left with")
        #expect(surface.now == Self.start.addingTimeInterval(300))
    }

    @Test func shownAgainWithNoTickMissedItRedrawsNothing() {
        let clock = MinuteClock(now: Self.start, ticking: false)
        let surface = SurfaceMinuteClock(following: clock)
        surface.setShowing(true, by: "list")
        surface.setShowing(false, by: "list")
        #expect(!redraws(surface) { surface.setShowing(true, by: "list") })
    }

    /// A fold swaps the list's container: the new list appears before or after the old one
    /// leaves, and a view can be told it appeared twice.
    @Test func aListThatReplacesAnotherKeepsTheSurfaceShowing() {
        let clock = MinuteClock(now: Self.start, ticking: false)
        let surface = SurfaceMinuteClock(following: clock)
        surface.setShowing(true, by: "stack")
        surface.setShowing(true, by: "split")
        surface.setShowing(true, by: "split")
        surface.setShowing(false, by: "stack")
        #expect(surface.isShowing)
        clock.tick(at: Self.start.addingTimeInterval(60))
        #expect(surface.now == Self.start.addingTimeInterval(60))
        surface.setShowing(false, by: "split")
        surface.setShowing(false, by: "split")
        #expect(!surface.isShowing)
        clock.tick(at: Self.start.addingTimeInterval(120))
        #expect(surface.now == Self.start.addingTimeInterval(60))
    }

    @Test func theSharedClocksOwnReadersStillTick() {
        let clock = MinuteClock(now: Self.start, ticking: false)
        let surface = SurfaceMinuteClock(following: clock)
        let told = Told()
        withObservationTracking { _ = clock.now } onChange: { told.value = true }
        clock.tick(at: Self.start.addingTimeInterval(60))
        #expect(told.value)
        #expect(clock.now == Self.start.addingTimeInterval(60))
        #expect(surface.now == Self.start)
    }

    /// The Workspaces list makes its clock the first time its body reads it. Made by reading the
    /// shared clock's `now`, the surface tied that body to the shared clock: the first minute
    /// mark after launch ran the list's body again in a tab that was not selected (2026-12-12:
    /// once per launch, 21.5 ms inside a frame of a Chief conversation).
    @Test func aSurfaceMadeInsideABodyDoesNotTieThatBodyToTheSharedClock() {
        let clock = MinuteClock(now: Self.start, ticking: false)
        let told = Told()
        let surface = withObservationTracking {
            let surface = SurfaceMinuteClock(following: clock)
            _ = surface.now
            return surface
        } onChange: { told.value = true }
        clock.tick(at: Self.start.addingTimeInterval(60))
        #expect(!told.value, "the body that made the surface was run again by the minute tick")
        #expect(surface.now == Self.start)
    }

    /// Showing a surface inside a tracked read (a list that appears while a body runs) ties
    /// nothing to the shared clock either: only the surface's own time is read.
    @Test func showingASurfaceReadsOnlyItsOwnTime() {
        let clock = MinuteClock(now: Self.start, ticking: false)
        let surface = SurfaceMinuteClock(following: clock)
        clock.tick(at: Self.start.addingTimeInterval(60))
        let told = Told()
        withObservationTracking { surface.setShowing(true, by: "list") } onChange: { told.value = true }
        #expect(surface.now == Self.start.addingTimeInterval(60))
        surface.setShowing(false, by: "list")
        told.value = false
        clock.tick(at: Self.start.addingTimeInterval(120))
        #expect(!told.value, "a hidden surface's reader was told of a tick")
    }

    @Test func aSurfaceThatIsGoneIsForgotten() {
        let clock = MinuteClock(now: Self.start, ticking: false)
        var surface: SurfaceMinuteClock? = SurfaceMinuteClock(following: clock)
        surface?.setShowing(true, by: "list")
        surface = nil
        clock.tick(at: Self.start.addingTimeInterval(60))
        #expect(clock.now == Self.start.addingTimeInterval(60))
    }
}
