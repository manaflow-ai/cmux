@testable import CmuxNextAgentPane
@testable import CmuxNextDaemon
import CmuxNextWakeups
import Testing

/// The app gives its waiting New Tab page the folder a New Tab key in the focused pane gives. That folder is read
/// from the pane's selected tab, and a terminal's folder changes while the pane and the tab stay the same (a `cd`, a
/// shell that starts in another folder than the one asked for). The app heard of a change of pane, of tab and of the
/// remembered choices only, so its page kept the folder from before and the key gave another: the page the key took
/// drew another folder's name until its next frame (films of 2026-12-08, New Tab from a terminal tab).
///
/// The watch (``AgentPaneNewTabFolderWatch``) reads the folder from a store's tab model here, as the app's reader
/// does, and must tell of each change of it, one time, a turn later; a change of the tab that is no change of its
/// folder and a read while nothing changed must cost no registration.
@MainActor @Suite
struct AgentPaneNewTabFolderWatchTests {
    @MainActor final class Counts {
        var changed = 0
        var reads = 0
    }

    /// One turn of the main queue: what the watch queued before this call has run when it returns.
    private static func mainQueueTurn() async {
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in MainDelivery().later { done.resume() } }
    }

    private static func terminalTab(surface: UInt64, cwd: String?) -> TabModel {
        TabModel(TabSnapshot(surface: SurfaceID(rawValue: surface), kind: .pty, title: "~", url: nil, cwd: cwd))
    }

    @Test func aFolderChangeOfTheSameTabIsToldOnceAndNothingElseIs() async throws {
        let tab = Self.terminalTab(surface: 1, cwd: "/tmp/watch/one")
        let counts = Counts()
        let watch = AgentPaneNewTabFolderWatch()
        let shape: [AnyHashable] = [ObjectIdentifier(tab)]
        let read: () -> String? = {
            watch.watch(shape: shape, folder: {
                counts.reads += 1
                return tab.cwd
            }, changed: { counts.changed += 1 })
        }

        #expect(read() == "/tmp/watch/one")
        try #require(watch.armings == 1, "fixture: the first read armed \(watch.armings) registrations, want 1")

        // The shell reports another folder: the pane and the tab are the same.
        tab.cwd = "/tmp/watch/two"
        #expect(counts.changed == 0, "the watch told of the change inside the tab's write, not a turn later")
        await Self.mainQueueTurn()
        #expect(counts.changed == 1, "a folder change of the selected tab was told \(counts.changed) times, want 1")
        #expect(watch.last == "/tmp/watch/two", "the watch holds \(watch.last ?? "nil") after the change, want the new folder")

        // And once more: the watch armed itself again when it read the new folder.
        tab.cwd = nil
        await Self.mainQueueTurn()
        #expect(counts.changed == 2, "the second folder change was told \(counts.changed - 1) times, want 1")
        #expect(watch.last == nil)

        // A change of the tab that is no change of its folder tells nothing and reads nothing.
        let (armed, reads) = (watch.armings, counts.reads)
        tab.titleText = "another title"
        await Self.mainQueueTurn()
        #expect(counts.changed == 2, "a title change was told as a folder change")
        #expect(counts.reads == reads, "a title change read the folder \(counts.reads - reads) times, want 0")

        // The app reads at each of its prepares: a read while nothing changed arms nothing.
        for _ in 0..<5 { _ = read() }
        #expect(watch.armings == armed, "five reads with no change armed \(watch.armings - armed) registrations, want 0")
        #expect(counts.changed == 2)
    }

    @Test func anotherTabIsWatchedFromTheReadThatNamesIt() async throws {
        let (first, second) = (Self.terminalTab(surface: 1, cwd: "/tmp/watch/same"), Self.terminalTab(surface: 2, cwd: "/tmp/watch/same"))
        let counts = Counts()
        let watch = AgentPaneNewTabFolderWatch()
        watch.watch(shape: [ObjectIdentifier(first)], folder: { first.cwd }, changed: { counts.changed += 1 })
        // The pane selects another tab in the same folder: no value the first read observed changed.
        watch.watch(shape: [ObjectIdentifier(second)], folder: { second.cwd }, changed: { counts.changed += 1 })
        #expect(watch.armings == 2, "a read that names another tab armed \(watch.armings - 1) registrations, want 1")

        second.cwd = "/tmp/watch/other"
        await Self.mainQueueTurn()
        #expect(counts.changed == 1, "a folder change of the tab named last was told \(counts.changed) times, want 1")

        first.cwd = "/tmp/watch/left"
        await Self.mainQueueTurn()
        #expect(counts.changed == 1, "a folder change of the tab left behind was told as the pane's")
    }
}
