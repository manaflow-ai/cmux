import AppKit
import CmuxNextWakeups
import Observation

/// Whether the person is at this Mac, for an agent's ask on the phone (CMUX-2252): with many agents at work the
/// phone rang for every question even while the person sat at the Mac, where the ask already showed. Away is any of:
/// the screen locked, the displays asleep, the Mac asleep, or no input for ``idleLimit``.
///
/// Events only, never a poll (plans/cmux-next/idle-wakeups.md): lock and sleep come from their notifications. Idle
/// is one ``DemandTimer`` deadline at the moment the last input would be ``idleLimit`` old, re-armed from the input
/// seen when it fires; once idle, the timer stops and the next pointer move, click, scroll or key (any app's,
/// through an event monitor held only while idle) makes the person present again.
@MainActor @Observable
final class AskPresence {
    /// No input for this long and the person is away.
    static let idleLimit: Duration = .seconds(120)

    /// Whether the person is away from this Mac.
    private(set) var away = false
    @ObservationIgnored private var state = State()
    @ObservationIgnored private let events: any SessionInputEvents
    @ObservationIgnored private let idleCheck = DemandTimer(owner: "AskPresence.idle")
    @ObservationIgnored private var observers: [(NotificationCenter, any NSObjectProtocol)] = []
    @ObservationIgnored private var monitors: [Any] = []

    /// What makes the person away; any one does.
    struct State: Equatable {
        var locked = false
        var displaysAsleep = false
        var macAsleep = false
        var idle = false

        var away: Bool { locked || displaysAsleep || macAsleep || idle }
    }

    init(events: any SessionInputEvents = WindowServerInputEvents()) {
        self.events = events
    }

    /// A presence that follows lock, sleep and input from now on.
    static func started() -> AskPresence {
        let presence = AskPresence()
        presence.start()
        return presence
    }

    /// Starts following lock, sleep and input; ``stop()`` ends it.
    func start() {
        guard observers.isEmpty else { return }
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, "com.apple.screenIsLocked") { $0.locked = true }
        observe(distributed, "com.apple.screenIsUnlocked") { $0.locked = false }
        observe(workspace, NSWorkspace.screensDidSleepNotification.rawValue) { $0.displaysAsleep = true }
        observe(workspace, NSWorkspace.screensDidWakeNotification.rawValue) { $0.displaysAsleep = false }
        observe(workspace, NSWorkspace.willSleepNotification.rawValue) { $0.macAsleep = true }
        observe(workspace, NSWorkspace.didWakeNotification.rawValue) { $0.macAsleep = false }
        checkIdle()
    }

    func stop() {
        for (center, observer) in observers { center.removeObserver(observer) }
        observers = []
        idleCheck.cancel()
        endInputWatch()
    }

    /// Applies one change to what makes the person away.
    func change(_ edit: (inout State) -> Void) {
        edit(&state)
        if away != state.away { away = state.away }
    }

    private func observe(_ center: NotificationCenter, _ name: String, _ edit: @escaping @Sendable (inout State) -> Void) {
        let observer = center.addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.change(edit)
                // Back at the Mac (unlocked, woken): the idle deadline counts from the input that came with it.
                if self?.state.idle == false { self?.checkIdle() }
            }
        }
        observers.append((center, observer))
    }

    /// Idle when the last input is ``idleLimit`` old; else one deadline when it would be.
    private func checkIdle() {
        let limit = Double(Self.idleLimit.components.seconds)
        let since = events.secondsSinceLastInput()
        guard since < limit else { return becameIdle() }
        idleCheck.schedule(after: .seconds(limit - since)) { [weak self] in await self?.checkIdle() }
    }

    private func becameIdle() {
        change { $0.idle = true }
        guard monitors.isEmpty else { return }
        let input: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: input, handler: { [weak self] _ in
            MainActor.assumeIsolated { self?.inputCame() }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: input, handler: { [weak self] event in
            self?.inputCame()
            return event
        }) { monitors.append(local) }
    }

    private func inputCame() {
        endInputWatch()
        change { $0.idle = false }
        checkIdle()
    }

    private func endInputWatch() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
    }
}
