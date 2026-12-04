import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// `AgentChatSurface.lastRestingStack` is set from `ChatTranscriptController.externalMetricsChanged`,
/// inside SwiftUI's update of the transcript (`updateUIViewController`). Writing defaults there posts
/// `UserDefaults.didChangeNotification` synchronously to every observer in the app (Settings, each
/// terminal surface) in the middle of the view update, once per chat page whose resting stack
/// differs from the last one: on cmux INTERNAL 20261204020635 a CPU report caught it inside the
/// SwiftUI transaction that kept re-running (92% CPU for 98 s). The value is kept in memory at once
/// and written to defaults once, after the update.
@MainActor
@Suite(.serialized) struct RestingStackPersistTests {
    @Test func settingTheLastRestingStackWritesNoDefaultsDuringTheUpdate() async throws {
        let suite = "RestingStackPersistTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let saved = AgentChatSurface.restingStackDefaults
        AgentChatSurface.restingStackDefaults = defaults
        defer { AgentChatSurface.restingStackDefaults = saved }

        var posted = 0
        let token = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: defaults, queue: nil) { _ in
            posted += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        // Two chat pages side by side (live neighbours) place different stacks in one update.
        let a = ChatRestingStack(height: 96, bottomGap: 60)
        let b = ChatRestingStack(height: 140, bottomGap: 60)
        for _ in 0..<50 {
            AgentChatSurface.lastRestingStack = a
            AgentChatSurface.lastRestingStack = b
        }
        #expect(posted == 0, "defaults written \(posted) times inside one update")
        #expect(AgentChatSurface.lastRestingStack == b)

        // After the update it is kept, once, with the last value.
        try await Task.sleep(for: .milliseconds(50))
        #expect(posted <= 1)
        let data = try #require(defaults.data(forKey: "cmux.chat.restingStack.v1"))
        #expect(try JSONDecoder().decode(ChatRestingStack.self, from: data) == b)
    }
}
