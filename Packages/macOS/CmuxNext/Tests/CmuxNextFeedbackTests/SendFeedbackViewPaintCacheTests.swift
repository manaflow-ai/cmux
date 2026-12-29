import AppKit
@testable import CmuxNextFeedback
import Foundation
import Testing

@MainActor
@Suite struct SendFeedbackViewPaintCacheTests {
    @Test func sendFeedbackViewCachesPaintStateAcrossSteadyStateAndRefreshesOnChanges() throws {
        _ = NSApplication.shared
        let suite = "cmux-feedback-paint-cache-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let log = FeedbackRequestLog()
        let view = SendFeedbackView(
            client: FeedbackClient(environment: [:], transport: recordingTransport(log, status: 200)),
            defaults: defaults,
            metadata: { FeedbackAppMetadata(appVersion: "1.0") },
            chooseImages: { _ in }
        )
        view.appearance = NSAppearance(named: .aqua)
        view.applyColors()
        let aquaPaint = try #require(view.appliedPaintState)
        #expect(!aquaPaint.overLimit)

        // Repeat steady-state applyColors retains cached paint state.
        view.applyColors()
        #expect(view.appliedPaintState == aquaPaint)

        // Appearance switch refreshes cached paint state.
        view.appearance = NSAppearance(named: .darkAqua)
        view.applyColors()
        let darkPaint = try #require(view.appliedPaintState)
        #expect(darkPaint != aquaPaint)

        // Crossing message length limit invalidates paint state so counterLabel updates to danger.
        view.setMessage(String(repeating: "a", count: view.settings.maxMessageLength + 1))
        view.applyColors()
        #expect(view.appliedPaintState?.overLimit == true)
        #expect(view.appliedPaintState != darkPaint)
    }
}
