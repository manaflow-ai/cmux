#if canImport(AppKit)
public import AppKit

/// The app's one set of presence observers: whether cmux is the active app, and whether the Mac is away (asleep, its
/// display asleep or its login session switched out). Those overlap, so the Mac is back only once each has ended.
/// The App makes one (`AppServices.presence`) and hands it to every subscriber, so each system notification has one
/// observer however many parts of the app follow it (the feed's presence, helper apps' lifecycle).
@MainActor
public final class AppPresence {
    public enum Event: Sendable, Equatable {
        case activated, deactivated
        /// One away reason began (it may overlap another; ``isAway`` says whether any holds).
        case away
        /// One away reason ended (another may still hold).
        case back
    }

    /// At least one away reason holds.
    public var isAway: Bool { !awayReasons.isEmpty }
    private var awayReasons = Set<Notification.Name>()
    private var observers: [MainActorObservation] = []
    private var subscribers: [ObjectIdentifier: Subscriber] = [:]

    private struct Subscriber {
        weak var owner: AnyObject?
        let handler: @MainActor (Event) -> Void
    }

    public init(app: NotificationCenter = .default, workspace: NotificationCenter = NSWorkspace.shared.notificationCenter) {
        observers = [
            MainActorObservation(NSApplication.didBecomeActiveNotification, center: app) { [weak self] in self?.tell(.activated) },
            MainActorObservation(NSApplication.didResignActiveNotification, center: app) { [weak self] in self?.tell(.deactivated) },
        ]
        for (leave, back) in [(NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
                              (NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
                              (NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)] {
            observers.append(MainActorObservation(leave, center: workspace) { [weak self] in
                guard let self else { return }
                awayReasons.insert(leave)
                tell(.away)
            })
            observers.append(MainActorObservation(back, center: workspace) { [weak self] in
                guard let self else { return }
                awayReasons.remove(leave)
                tell(.back)
            })
        }
    }

    /// Calls `handler` with each event until ``unsubscribe(_:)`` or `owner` goes away; one handler per owner.
    public func subscribe(_ owner: AnyObject, _ handler: @escaping @MainActor (Event) -> Void) {
        subscribers[ObjectIdentifier(owner)] = Subscriber(owner: owner, handler: handler)
    }

    public func unsubscribe(_ owner: AnyObject) {
        subscribers[ObjectIdentifier(owner)] = nil
    }

    private func tell(_ event: Event) {
        subscribers = subscribers.filter { $0.value.owner != nil }
        for subscriber in subscribers.values { subscriber.handler(event) }
    }
}
#endif
