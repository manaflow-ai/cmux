import CmuxTelemetryUplink
import Foundation
import Testing
@testable import CmuxMobileResources

@MainActor @Suite struct LaunchSentinelTests {
    let launch = Date(timeIntervalSince1970: 1_800_000_000)

    private func run(_ store: MemoryStateStore, identity: RunIdentity = Fixtures.identity, at: Date, foreground: Bool = true) -> (LaunchSentinel, PreviousRun?) {
        let sentinel = LaunchSentinel(store: store)
        let previous = sentinel.begin(identity: identity, now: at, foreground: foreground)
        return (sentinel, previous)
    }

    @Test func aFirstLaunchReportsNothing() {
        #expect(run(MemoryStateStore(), at: launch).1 == nil)
    }

    @Test func aCleanTerminateIsClean() throws {
        let store = MemoryStateStore()
        let (first, _) = run(store, at: launch)
        first.beat(now: launch + 90, foreground: true)
        first.willTerminate(now: launch + 100, foreground: true)
        let previous = try #require(run(store, at: launch + 500).1)
        #expect(previous.reason == .clean)
        #expect(previous.wasForeground)
        #expect(previous.runtimeS == 100)
    }

    @Test func diedInTheForegroundIsUncleanAndWasForeground() throws {
        let store = MemoryStateStore()
        let (first, _) = run(store, at: launch)
        first.beat(now: launch + 30, foreground: true)
        first.beat(now: launch + 60, foreground: true)
        let previous = try #require(run(store, at: launch + 600).1)
        #expect(previous.reason == .unknownUnclean)
        #expect(previous.wasForeground)
        #expect(previous.runtimeS == 60)
    }

    @Test func killedWhileSuspendedInTheBackgroundIsUncleanNotForeground() throws {
        let store = MemoryStateStore()
        let (first, _) = run(store, at: launch)
        first.beat(now: launch + 45, foreground: true)
        first.beat(now: launch + 50, foreground: false)
        let previous = try #require(run(store, at: launch + 7_200).1)
        #expect(previous.reason == .unknownUnclean)
        #expect(previous.wasForeground == false)
        // The runtime is what was known: it stops at the last beat, not at the unseen kill.
        #expect(previous.runtimeS == 50)
    }

    @Test func aBackgroundLaunchThatNeverCameForwardIsNotForeground() throws {
        let store = MemoryStateStore()
        _ = run(store, at: launch, foreground: false)
        let previous = try #require(run(store, at: launch + 900).1)
        #expect(previous.reason == .unknownUnclean)
        #expect(previous.wasForeground == false)
        #expect(previous.runtimeS == 0)
    }

    @Test func aChangedBuildIsAnAppUpdateEvenAfterAnUncleanEnd() throws {
        let store = MemoryStateStore()
        _ = run(store, at: launch)
        var next = Fixtures.identity
        next.build = "451"
        let previous = try #require(run(store, identity: next, at: launch + 1_000).1)
        #expect(previous.reason == .appUpdate)
        #expect(previous.build == "450")
        #expect(previous.version == "1.2.0")
    }

    @Test func aChangedVersionIsAnAppUpdate() throws {
        let store = MemoryStateStore()
        _ = run(store, at: launch)
        var next = Fixtures.identity
        next.version = "1.3.0"
        #expect(try #require(run(store, identity: next, at: launch + 1_000).1).reason == .appUpdate)
    }

    @Test func aChangedOSBuildIsAnOSUpdate() throws {
        let store = MemoryStateStore()
        _ = run(store, at: launch)
        var next = Fixtures.identity
        next.osVersion = "Version 26.5 (Build 23F1)"
        #expect(try #require(run(store, identity: next, at: launch + 1_000).1).reason == .osUpdate)
    }

    @Test func aCleanTerminateWinsOverAnUpdate() throws {
        let store = MemoryStateStore()
        let (first, _) = run(store, at: launch)
        first.willTerminate(now: launch + 10, foreground: true)
        var next = Fixtures.identity
        next.build = "451"
        #expect(try #require(run(store, identity: next, at: launch + 1_000).1).reason == .clean)
    }

    @Test func aClockSetBackNeverMakesANegativeRuntime() throws {
        let store = MemoryStateStore()
        let (first, _) = run(store, at: launch)
        first.beat(now: launch - 3_600, foreground: true)
        #expect(try #require(run(store, at: launch + 10).1).runtimeS == 0)
    }

    @Test func eachLaunchReportsTheRunBeforeItOnly() throws {
        let store = MemoryStateStore()
        let (first, _) = run(store, at: launch)
        first.willTerminate(now: launch + 5, foreground: false)
        let (second, previous) = run(store, at: launch + 100)
        #expect(previous?.reason == .clean)
        second.beat(now: launch + 130, foreground: true)
        let third = try #require(run(store, at: launch + 400).1)
        #expect(third.reason == .unknownUnclean)
        #expect(third.runtimeS == 30)
    }

    // `resources.sentinelWrite=away`: the beats of an app on screen are written away from the main thread.

    /// A real file store in a directory of its own, as the app's (`FileResourceStateStore`).
    private func fileStore() -> FileResourceStateStore {
        FileResourceStateStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("sentinel-" + UUID().uuidString, isDirectory: true))
    }

    @Test func aBeatWrittenAwayNeverUndoesTheCleanEnd() throws {
        let store = fileStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let first = LaunchSentinel(store: store, writesAway: true)
        _ = first.begin(identity: Fixtures.identity, now: launch, foreground: true)
        // Many beats on their way to the file when the end comes: the end is the file's last word.
        for second in 1...200 { first.beat(now: launch + Double(second), foreground: true) }
        first.willTerminate(now: launch + 300, foreground: true)
        let previous = try #require(LaunchSentinel(store: store, writesAway: true).begin(identity: Fixtures.identity, now: launch + 900, foreground: true))
        #expect(previous.reason == .clean)
        #expect(previous.wasForeground)
        #expect(previous.runtimeS == 300)
    }

    @Test func aMoveToTheBackgroundIsInTheFileWhenItReturns() throws {
        let store = fileStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let first = LaunchSentinel(store: store, writesAway: true)
        _ = first.begin(identity: Fixtures.identity, now: launch, foreground: true)
        for second in 1...50 { first.beat(now: launch + Double(second), foreground: true) }
        first.beat(now: launch + 60, foreground: false)
        // Read at once, as the next launch would after a kill right behind the move.
        let state = try #require(store.load(SentinelState.self, key: LaunchSentinel.storeKey))
        #expect(state.foreground == false)
        #expect(state.lastBeat == launch + 60)
        #expect(state.terminated == false)
    }

    @Test func aBeatWrittenAwayReachesTheFile() throws {
        let store = fileStore()
        defer { try? FileManager.default.removeItem(at: store.directory) }
        let first = LaunchSentinel(store: store, writesAway: true)
        _ = first.begin(identity: Fixtures.identity, now: launch, foreground: true)
        first.beat(now: launch + 30, foreground: true)
        // The next write that waits (the app leaving the screen) comes after it; the one before is in the file by then.
        first.beat(now: launch + 30, foreground: true)
        first.beat(now: launch + 31, foreground: false)
        first.beat(now: launch + 61, foreground: true)
        first.beat(now: launch + 62, foreground: false)
        let previous = try #require(LaunchSentinel(store: store, writesAway: false).begin(identity: Fixtures.identity, now: launch + 500, foreground: true))
        #expect(previous.reason == .unknownUnclean)
        #expect(previous.wasForeground == false)
        #expect(previous.runtimeS == 62)
    }

    @Test func theRecordCarriesTheCatalogFields() {
        let previous = PreviousRun(reason: .unknownUnclean, wasForeground: true, runtimeS: 61, build: "450", version: "1.2.0")
        let record = previous.record(at: launch)
        #expect(record.kind == .appExit)
        #expect(record.code("reason") == "unknown_unclean")
        #expect(record.code("source") == "sentinel")
        #expect(record.flag("was_foreground") == true)
        #expect(record.number("runtime_s") == 61)
        #expect(record.code("prev_build") == "450")
        #expect(record.code("prev_version") == "1_2_0")
    }

    @Test func anEmptyBuildIsLeftOut() {
        let record = PreviousRun(reason: .clean, wasForeground: false, runtimeS: 0, build: "", version: "").record(at: launch)
        #expect(record.fields["prev_build"] == nil)
        #expect(record.fields["prev_version"] == nil)
    }

    @Test func theFileStoreRoundTripsTheSentinel() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sentinel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = FileResourceStateStore(directory: directory)
        let state = SentinelState(launchedAt: launch, lastBeat: launch + 5, foreground: true, identity: Fixtures.identity)
        store.save(state, key: "launch-sentinel")
        #expect(store.load(SentinelState.self, key: "launch-sentinel") == state)
        #expect(store.load(SentinelState.self, key: "missing") == nil)
    }
}
