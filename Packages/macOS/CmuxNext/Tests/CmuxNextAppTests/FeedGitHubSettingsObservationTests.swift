import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextSettings
import Foundation
import Testing

@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct FeedGitHubSettingsObservationTests {
    private func fixture(enabled: Bool, interval: Double) throws -> SettingsController {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("feed-settings-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("cmux-next.json")
        try write(url, enabled: enabled, interval: interval)
        return SettingsController(registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url, managedWatchFiles: [])
    }

    private func write(_ url: URL, enabled: Bool, interval: Double) throws {
        try Data("{\"feed\":{\"github\":{\"enabled\":\(enabled),\"pollIntervalSeconds\":\(interval)}}}".utf8).write(to: url)
    }

    private func clean(_ settings: SettingsController) {
        settings.stop()
        try? FileManager.default.removeItem(at: settings.file.url.deletingLastPathComponent())
    }

    @Test func replacingBeforeTheFirstLoadRetiresTheOldTask() async throws {
        let first = try fixture(enabled: true, interval: 180)
        defer { clean(first) }
        let second = try fixture(enabled: false, interval: 240)
        defer { clean(second) }
        let observation = FeedGitHubSettingsObservation()
        defer { observation.stop() }
        var oldDeliveries = 0
        let old = observation.follow(first) { _ in oldDeliveries += 1 }
        let (values, continuation) = AsyncStream<FeedGitHubSettings>.makeStream()
        let current = observation.follow(second) { continuation.yield($0) }
        #expect(old.isCancelled)
        await old.value
        await first.reload()
        #expect(oldDeliveries == 0)
        await second.reload()
        var iterator = values.makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial == second.snapshot.feedGitHub)
        observation.stop()
        await current.value
        #expect(current.isCancelled)
    }

    @Test func replacingAfterDeliveryAndStoppingRetireTheSubscription() async throws {
        let settings = try fixture(enabled: false, interval: 180)
        defer { clean(settings) }
        await settings.reload()
        let observation = FeedGitHubSettingsObservation()
        defer { observation.stop() }
        let (oldValues, oldContinuation) = AsyncStream<FeedGitHubSettings>.makeStream()
        var oldDeliveries = 0
        let old = observation.follow(settings) { value in
            oldDeliveries += 1
            oldContinuation.yield(value)
        }
        var oldIterator = oldValues.makeAsyncIterator()
        let initial = await oldIterator.next()
        #expect(initial == settings.snapshot.feedGitHub)

        let (values, continuation) = AsyncStream<FeedGitHubSettings>.makeStream()
        var deliveries = 0
        let current = observation.follow(settings) { value in
            deliveries += 1
            continuation.yield(value)
        }
        #expect(old.isCancelled)
        await old.value
        var iterator = values.makeAsyncIterator()
        let replaced = await iterator.next()
        #expect(replaced == initial)
        try write(settings.file.url, enabled: true, interval: 240)
        await settings.reload()
        let updated = await iterator.next()
        #expect(updated == settings.snapshot.feedGitHub)
        #expect(updated != initial)
        #expect(oldDeliveries == 1)
        #expect(deliveries == 2)

        observation.stop()
        #expect(current.isCancelled)
        await current.value
        try write(settings.file.url, enabled: false, interval: 300)
        await settings.reload()
        #expect(deliveries == 2)
    }

    @Test func releasingTheOwnerCancelsTheSuspendedTask() async throws {
        let settings = try fixture(enabled: true, interval: 180)
        defer { clean(settings) }
        await settings.reload()
        var observation: FeedGitHubSettingsObservation? = FeedGitHubSettingsObservation()
        weak var released = observation
        let (values, continuation) = AsyncStream<FeedGitHubSettings>.makeStream()
        let task = try #require(observation).follow(settings) { continuation.yield($0) }
        var iterator = values.makeAsyncIterator()
        let initial = await iterator.next()
        #expect(initial == settings.snapshot.feedGitHub)
        observation = nil
        #expect(released == nil)
        #expect(task.isCancelled)
        await task.value
    }
}
