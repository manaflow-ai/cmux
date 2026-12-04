#if os(iOS)
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileFeed

/// I37 (2026-12-03): "Couldn't clear notifications" and "Couldn't mark notifications as read"
/// say the next step. Their alerts' Try Again runs the same request as the Filter menu's row
/// (``FeedNotificationActions``): a failure sets the alert's text, and a Try Again that works
/// leaves it as the alert closed it.
@MainActor @Suite(.serialized) struct FeedNotificationTryAgainTests {
    struct Refused: LocalizedError {
        var errorDescription: String? { "The Mac couldn't do that right now." }
    }

    final class Box { var failure: String? }

    func binding(_ box: Box) -> Binding<String?> {
        Binding(get: { box.failure }, set: { box.failure = $0 })
    }

    @Test func clearAllFailsThenTryAgainClears() async {
        let routing = FeedRouting.shared
        let saved = routing.clearAllNotifications
        defer { routing.clearAllNotifications = saved }
        var calls = 0
        var fails = true
        routing.clearAllNotifications = {
            calls += 1
            if fails { throw Refused() }
        }
        let box = Box()
        await FeedNotificationActions.clearAll(failure: binding(box))?.value
        #expect(box.failure == "The Mac couldn't do that right now.")
        // The alert closes (its binding clears) and Try Again runs the same request.
        box.failure = nil
        fails = false
        await FeedNotificationActions.clearAll(failure: binding(box))?.value
        #expect(calls == 2)
        #expect(box.failure == nil)
    }

    @Test func markAllReadFailsThenTryAgainMarks() async {
        let routing = FeedRouting.shared
        let saved = routing.markAllNotificationsRead
        defer { routing.markAllNotificationsRead = saved }
        var calls = 0
        var fails = true
        routing.markAllNotificationsRead = {
            calls += 1
            if fails { throw Refused() }
            return 3
        }
        let store = FeedStore(items: [])
        let box = Box()
        await FeedNotificationActions.markAllRead(store, failure: binding(box))?.value
        #expect(box.failure == "The Mac couldn't do that right now.")
        box.failure = nil
        fails = false
        await FeedNotificationActions.markAllRead(store, failure: binding(box))?.value
        #expect(calls == 2)
        #expect(box.failure == nil)
    }

    @Test func withNoMacActionNothingRuns() async {
        let routing = FeedRouting.shared
        let savedClear = routing.clearAllNotifications
        let savedMark = routing.markAllNotificationsRead
        defer {
            routing.clearAllNotifications = savedClear
            routing.markAllNotificationsRead = savedMark
        }
        routing.clearAllNotifications = nil
        routing.markAllNotificationsRead = nil
        let box = Box()
        #expect(FeedNotificationActions.clearAll(failure: binding(box)) == nil)
        #expect(FeedNotificationActions.markAllRead(FeedStore(items: []), failure: binding(box)) == nil)
        #expect(box.failure == nil)
    }
}
#endif
