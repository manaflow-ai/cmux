#if os(iOS)
import Foundation
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// cmux#74455: the iPhone hung on a black screen at 98% CPU. Two live agent chats of one pane (the
/// horizontal tabs' neighbour pages) each wrote their own resting stack to `UserDefaults` from
/// `updateUIViewController`; each write posted `didChangeNotification`, SwiftUI's `@AppStorage`
/// re-ran the tabs screen on it, and that update measured both chats again, forever. A
/// measurement now stays in memory; defaults are written when the app goes to the background.
@MainActor
@Suite(.serialized) struct RestingStackMemoryTests {
    let question = ChatRestingStack(height: 212, bottomGap: 42)
    let empty = ChatRestingStack(height: 96, bottomGap: 42)

    /// Counts the notifications SwiftUI's `@AppStorage` invalidates its views on.
    final class ChangeCounter: @unchecked Sendable {
        private(set) var count = 0
        private var token: (any NSObjectProtocol)?
        init(_ defaults: UserDefaults) {
            token = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults,
                                                           queue: nil) { [weak self] _ in self?.count += 1 }
        }
        deinit { token.map(NotificationCenter.default.removeObserver) }
    }

    static func freshDefaults() -> UserDefaults {
        let name = "RestingStackMemoryTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    /// The hang's shape: two pages measure, alternately, update after update. No defaults write,
    /// so nothing re-runs the screen.
    @Test func twoPagesMeasuringInTurnNeverWriteDefaults() {
        let defaults = Self.freshDefaults()
        let changes = ChangeCounter(defaults)
        let memory = RestingStackMemory(defaults: defaults)
        for _ in 0..<500 {
            memory.remember(question)
            memory.remember(empty)
        }
        #expect(changes.count == 0)
        #expect(defaults.data(forKey: RestingStackMemory.defaultsKey) == nil)
        #expect(memory.value == empty)
    }

    /// Saved once when the app leaves the foreground, and only a change is written.
    @Test func saveWritesOnlyAChange() {
        let defaults = Self.freshDefaults()
        let changes = ChangeCounter(defaults)
        let memory = RestingStackMemory(defaults: defaults)
        memory.save()
        #expect(changes.count == 0)
        memory.remember(question)
        memory.save()
        #expect(changes.count == 1)
        memory.remember(empty)
        memory.remember(question)
        memory.save()
        #expect(changes.count == 1)
        memory.remember(empty)
        memory.save()
        #expect(changes.count == 2)
    }

    /// A relaunch starts from the saved value (a terminal tab opened first still places its card).
    @Test func aRelaunchReadsTheSavedStack() {
        let defaults = Self.freshDefaults()
        let first = RestingStackMemory(defaults: defaults)
        first.remember(question)
        first.save()
        let relaunched = RestingStackMemory(defaults: defaults)
        #expect(relaunched.value == question)
        // Nothing new: going to the background again writes nothing.
        let changes = ChangeCounter(defaults)
        relaunched.save()
        #expect(changes.count == 0)
    }

    /// Going to the background saves the in-memory value (a private center, so the test does not
    /// wake the app's own observers).
    @Test func goingToTheBackgroundSaves() {
        let defaults = Self.freshDefaults()
        let center = NotificationCenter()
        let memory = RestingStackMemory(defaults: defaults, savingOnBackgroundOf: center)
        memory.remember(question)
        #expect(defaults.data(forKey: RestingStackMemory.defaultsKey) == nil)
        center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        let written = defaults.data(forKey: RestingStackMemory.defaultsKey)
            .flatMap { try? JSONDecoder().decode(ChatRestingStack.self, from: $0) }
        #expect(written == question)
        withExtendedLifetime(memory) {}
    }

    /// The app's own: a page's measurement through `AgentChatSurface` never writes the standard
    /// defaults.
    @Test func theSurfaceStaticKeepsMeasurementsInMemory() {
        let defaults = UserDefaults.standard
        let before = AgentChatSurface.lastRestingStack
        defer { AgentChatSurface.lastRestingStack = before }
        let saved = defaults.data(forKey: RestingStackMemory.defaultsKey)
        let changes = ChangeCounter(defaults)
        for _ in 0..<100 {
            AgentChatSurface.lastRestingStack = question
            AgentChatSurface.lastRestingStack = empty
        }
        #expect(AgentChatSurface.lastRestingStack == empty)
        #expect(changes.count == 0)
        #expect(defaults.data(forKey: RestingStackMemory.defaultsKey) == saved)
    }
}
#endif
