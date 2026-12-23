// SPDX-License-Identifier: GPL-3.0-or-later
import AppKit
import ApplicationServices
import Foundation

/// What iPhone Mirroring's window asks of the person, read from its prompt's text and buttons (the
/// `prompt_kind` field of `window` and `screenshot`). English text only; another language reads as
/// ``unknown`` or ``connect``, which still names a step.
enum MirroringPrompt: String, Sendable, Equatable {
    /// No prompt: the phone's screen shows.
    case none
    /// The phone is unlocked and in use; iPhone Mirroring resumes once it is locked.
    case inUse = "in_use"
    /// The phone must be unlocked once (after a restart) before it can be mirrored.
    case unlock
    /// A button waits for the person (Connect, Try Again).
    case connect
    /// Connecting, or a prompt (or accessibility) this side cannot read.
    case unknown

    static func of(texts: [String], hasButton: Bool) -> MirroringPrompt {
        let text = texts.joined(separator: " ").lowercased()
        if text.isEmpty { return hasButton ? .connect : .none }
        // "iPhone in Use", "Lock your iPhone to ...": "lock" as a word, never "unlock".
        if text.contains("in use") || text.range(of: #"\block\b"#, options: .regularExpression) != nil { return .inUse }
        if text.contains("unlock") { return .unlock }
        return hasButton ? .connect : .unknown
    }

    /// A prompt that waits for the person; waiting longer will not change it.
    var settled: Bool { self != .unknown }
}

/// The `launch` op: starts iPhone Mirroring hidden and in the background when it is not running (Launch
/// Services' `activates = false`, `hides = true`: never fronted, the person's focus untouched; a window
/// macOS shows anyway stays where it put it), then waits for its window and for its prompt to settle
/// (the phone's screen, or a step for the person), woken by the app's accessibility notifications, never a
/// sleep. At the deadline it answers whatever window there is (still connecting), or `mirroring_no_window`.
/// A running app is never relaunched, reopened or activated.
struct MirroringLaunch {
    static let defaultWaitMilliseconds = 12_000.0
    /// Under the app's 25 s call timeout (`CmuxRemoteService.iphoneMirroring`).
    static let maxWaitMilliseconds = 20_000.0

    /// The window as `window` reads it.
    var find: () -> Result<IPhoneMirroring.WindowState, IPhoneMirroring.Failure>
    /// The running app's pid, if any.
    var running: () -> pid_t?
    /// Starts the app hidden, in the background; answers its pid once Launch Services has launched it.
    var start: (_ deadline: Date) -> Result<pid_t, IPhoneMirroring.Failure>
    /// Watches `pid`'s windows and accessibility tree; `wait(until:)` returns on the next change or the deadline.
    var watch: (_ pid: pid_t) -> any MirroringAppWatch
    var now: () -> Date = { Date() }

    func run(timeout: TimeInterval) -> Result<[String: Any], IPhoneMirroring.Failure> {
        let deadline = now().addingTimeInterval(timeout)
        if case .success(let state) = find(), state.promptKind.settled { return .success(Self.fields(state, launched: false)) }
        var launched = false
        let pid: pid_t
        if let running = running() {
            pid = running
        } else {
            switch start(deadline) {
            case .failure(let failure): return .failure(failure)
            case .success(let started): pid = started
            }
            launched = true
        }
        // Watch before looking, so a change between the look and the wait still wakes it.
        let watcher = watch(pid)
        while true {
            let found = find()
            if case .success(let state) = found, state.promptKind.settled || now() >= deadline {
                return .success(Self.fields(state, launched: launched))
            }
            if now() >= deadline {
                if case .failure(.notRunning) = found { return .failure(.notRunning) }
                return .failure(.noWindow)
            }
            watcher.wait(until: deadline)
        }
    }

    static func fields(_ state: IPhoneMirroring.WindowState, launched: Bool) -> [String: Any] {
        var fields = state.fields
        fields["launched"] = launched
        return fields
    }

    static var live: MirroringLaunch {
        MirroringLaunch(
            find: { IPhoneMirroring().window() },
            running: { IPhoneMirroring.runningApp()?.processIdentifier },
            start: startHidden(until:),
            watch: { MirroringAccessibilityWatch(pid: $0) })
    }

    /// Launch Services opens the app hidden and inactive; its completion is the answer (bounded by `deadline`).
    static func startHidden(until deadline: Date) -> Result<pid_t, IPhoneMirroring.Failure> {
        guard AXIsProcessTrusted() else { return .failure(.permission("Accessibility")) }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: IPhoneMirroring.bundleID) else {
            return .failure(.failed("iPhone Mirroring is not on this Mac"))
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.hides = true
        configuration.addsToRecentItems = false
        configuration.promptsUserIfNeeded = false
        let answer = LaunchAnswer()
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { app, error in
            if let app {
                answer.set(.success(app.processIdentifier))
            } else {
                answer.set(.failure(.failed("could not start iPhone Mirroring: \(error.map { "\($0)" } ?? "no app")")))
            }
        }
        guard answer.done.wait(timeout: .now() + max(deadline.timeIntervalSinceNow, 0)) == .success else {
            return .failure(.failed("iPhone Mirroring did not start in time"))
        }
        return answer.result ?? .failure(.failed("could not start iPhone Mirroring"))
    }

    private final class LaunchAnswer: @unchecked Sendable {
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var value: Result<pid_t, IPhoneMirroring.Failure>?
        var result: Result<pid_t, IPhoneMirroring.Failure>? {
            lock.lock()
            defer { lock.unlock() }
            return value
        }

        func set(_ result: Result<pid_t, IPhoneMirroring.Failure>) {
            lock.lock()
            value = result
            lock.unlock()
            done.signal()
        }
    }
}

/// Wakes a wait when an app's windows or its accessibility tree change.
protocol MirroringAppWatch: AnyObject {
    func wait(until deadline: Date)
}

/// An accessibility observer on the app, on the waiting thread's run loop (the worker's mirroring queue,
/// never main): a window created, an element created or destroyed, a layout, value or title change.
final class MirroringAccessibilityWatch: MirroringAppWatch {
    private static let notifications = [
        kAXWindowCreatedNotification, kAXCreatedNotification, kAXUIElementDestroyedNotification,
        kAXLayoutChangedNotification, kAXValueChangedNotification, kAXTitleChangedNotification, kAXResizedNotification,
    ]
    /// How long a wait lasts while the just-started app cannot take an observer yet (its accessibility
    /// server is not up): the next wait registers again.
    static let registerRetry: TimeInterval = 0.25

    private let pid: pid_t
    private let app: AXUIElement
    private var observer: AXObserver?
    /// The waiting thread's run loop, where the observer's source sits.
    private let runLoop = CFRunLoopGetCurrent()
    private var registered = false

    init(pid: pid_t) {
        self.pid = pid
        app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 1)
        register()
    }

    deinit {
        guard let observer else { return }
        for name in Self.notifications { AXObserverRemoveNotification(observer, app, name as CFString) }
        CFRunLoopRemoveSource(runLoop, AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    private func register() {
        if observer == nil {
            var created: AXObserver?
            // The callback only wakes the run loop; the waiter looks at the window again.
            guard AXObserverCreate(pid, { _, _, _, _ in }, &created) == .success, let created else { return }
            observer = created
            CFRunLoopAddSource(runLoop, AXObserverGetRunLoopSource(created), .defaultMode)
        }
        guard let observer else { return }
        var added = 0
        for name in Self.notifications where AXObserverAddNotification(observer, app, name as CFString, nil) == .success {
            added += 1
        }
        registered = added > 0
    }

    func wait(until deadline: Date) {
        if !registered { register() }
        let remaining = max(deadline.timeIntervalSinceNow, 0)
        let bound = registered ? remaining : min(remaining, Self.registerRetry)
        _ = CFRunLoopRunInMode(.defaultMode, bound, true)
    }
}
