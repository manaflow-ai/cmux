import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// `AgentChatSurface.lastRestingStack` is set by every workspace tab's transcript on every update. While an answer
/// streams, two tabs that rest with different stacks (100 pt streaming, 48 pt idle) take turns setting it. Each set
/// was a defaults write, and each write's change notification made every defaults observer read again on the main
/// thread: about 60 writes a second and 7% of the main thread (2026-12-04 hang tour). The value now lives in memory,
/// and defaults get it once it settles.
@MainActor @Suite struct ChatRestingStackStoreTests {
    let streaming = ChatRestingStack(height: 100, bottomGap: 90)
    let idle = ChatRestingStack(height: 48, bottomGap: 90)

    /// A fresh defaults domain per test, and a counter of its change notifications.
    @MainActor final class Domain {
        let name = "cmux.tests.restingStack.\(UUID().uuidString)"
        let defaults: UserDefaults
        private(set) var writes = 0
        private var token: (any NSObjectProtocol)?

        init() {
            defaults = UserDefaults(suiteName: name)!
            token = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.writes += 1 }
            }
        }

        func close() {
            token.map(NotificationCenter.default.removeObserver)
            defaults.removePersistentDomain(forName: name)
        }

        func stored() -> ChatRestingStack? {
            defaults.data(forKey: ChatRestingStackStore.key).flatMap { try? JSONDecoder().decode(ChatRestingStack.self, from: $0) }
        }
    }

    @Test func twoTabsTakingTurnsWriteNothingWhileTheyAlternate() {
        let domain = Domain()
        defer { domain.close() }
        let store = ChatRestingStackStore(defaults: domain.defaults, saveDelay: .seconds(60))
        for frame in 0..<120 { store.value = frame.isMultiple(of: 2) ? streaming : idle }
        // Every read sees the latest value at once.
        #expect(store.value == idle)
        #expect(domain.writes == 0)
        #expect(domain.stored() == nil)
        #expect(store.hasPendingSave)
    }

    @Test func theSettledValueReachesDefaultsOnce() async throws {
        let domain = Domain()
        defer { domain.close() }
        let store = ChatRestingStackStore(defaults: domain.defaults, saveDelay: .milliseconds(50))
        for frame in 0..<30 { store.value = frame.isMultiple(of: 2) ? idle : streaming }
        try await Task.sleep(for: .milliseconds(400))
        #expect(domain.writes == 1)
        #expect(domain.stored() == streaming)
        #expect(!store.hasPendingSave)
        // A relaunch reads it back.
        #expect(ChatRestingStackStore(defaults: domain.defaults).value == streaming)
    }

    @Test func aValueThatComesBackToWhatDefaultsHoldWritesNothing() {
        let domain = Domain()
        defer { domain.close() }
        let first = ChatRestingStackStore(defaults: domain.defaults)
        first.value = idle
        first.save()
        #expect(domain.writes == 1)
        let store = ChatRestingStackStore(defaults: domain.defaults, saveDelay: .seconds(60))
        store.value = streaming
        store.value = idle
        #expect(!store.hasPendingSave)
        store.save()
        #expect(domain.writes == 1)
    }

    @Test func settingTheSameValueAgainSchedulesNothing() {
        let domain = Domain()
        defer { domain.close() }
        let store = ChatRestingStackStore(defaults: domain.defaults, saveDelay: .seconds(60))
        store.value = idle
        store.save()
        for _ in 0..<60 { store.value = idle }
        #expect(!store.hasPendingSave)
        #expect(domain.writes == 1)
    }
}
