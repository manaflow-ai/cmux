import Foundation

/// The click handlers of the last web notifications, by banner id.
@MainActor
package final class WebNotificationClicks {
    package init() {}
    private var handlers: [String: @MainActor () -> Void] = [:]
    private var order: [String] = []
    private static let limit = 32

    package func add(_ banner: String, _ click: @escaping @MainActor () -> Void) {
        handlers[banner] = click
        order.append(banner)
        if order.count > Self.limit { handlers[order.removeFirst()] = nil }
    }

    /// Runs the page's handler of banner `bannerID`, if it was a web notification.
    package func run(bannerID: String) {
        handlers[bannerID]?()
    }
}
