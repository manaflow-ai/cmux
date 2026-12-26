public import AppKit
import Darwin

/// Whether a key or mouse event in an agent pane is the person's own input, for the pane's gesture
/// monitor (``AgentPaneUserGestures``; cx-ocdz). A click another process posts (CGEventPost: a
/// computer-use agent, a script) on the permission card's Allow must not count: only the person may
/// allow (cx-1l61), and the page answers whatever click reaches it.
///
/// The person's input comes from the HID system, whose events carry source pid 0. Besides that,
/// only the Apple services a person drives the Mac through (Screen Sharing, Universal Control, the
/// Accessibility Keyboard) count, named by their path under the SIP-protected /System. Never
/// System Events or any other Apple tool a script can drive. DEBUG automation (`debug.key`,
/// `debug.agent_pane click`) acts as the person on purpose, so this process's own events count in
/// DEBUG builds only.
enum AgentPanePersonInput {
    static let personServices = [
        "/System/Library/CoreServices/RemoteManagement/screensharingd.bundle/",
        "/System/Library/CoreServices/UniversalControl.app/",
        "/System/Library/CoreServices/AssistiveControl.app/",
    ]

    /// `sources`: the posting processes' paths (the pane's ``AgentPaneView/eventSources``). No system call: a process not
    /// read yet is not the person's (the safe default: a gesture is never granted on a guess) until
    /// ``EventSourceProcesses`` has read it off the main thread.
    static func isPerson(_ event: NSEvent, sources: EventSourceProcesses) -> Bool { // perf-hot: 2us key-dispatch (every key- and mouse-down in an agent pane)
        guard let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) else { return false }
        if source == 0 { return true }
        #if DEBUG
        if source == Int64(EventSourceProcesses.ownPID) { return true }
        #endif
        guard source > 0, let pid = pid_t(exactly: source), let path = sources.path(of: pid) else { return false }
        return personServices.contains { path.hasPrefix($0) }
    }

    /// Whether the event AppKit is dispatching now (a menu choice, a shortcut, a drop) is the
    /// person's; none (a call from outside an event) is not.
    @MainActor static func currentIsPerson(sources: EventSourceProcesses) -> Bool {
        NSApp.currentEvent.map { isPerson($0, sources: sources) } ?? false
    }

    /// Records the gesture of a native choice (a menu item, a shortcut, a drop) only when the event
    /// in dispatch is the person's: a posted click or key, or a scripted run, grants nothing.
    /// `answer`: the native permission shortcut, which may answer a prompt as a click does.
    @MainActor static func record(_ gestures: AgentPaneUserGestures, sources: EventSourceProcesses, if byPerson: Bool = true,
                                  answer: Bool = false, event: NSEvent? = NSApp.currentEvent) {
        if byPerson, let event, isPerson(event, sources: sources) { gestures.record(click: answer) }
    }

    /// The pid of the process that posted `event`, when it is another process (not the HID system's
    /// 0, not this process): the pid ``EventSourceProcesses`` reads. No system call.
    static func postingPID(_ event: NSEvent) -> pid_t? {
        guard let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID), source > 0,
              source != Int64(EventSourceProcesses.ownPID) else { return nil }
        return pid_t(exactly: source)
    }

    /// The executable path of process `pid` (`proc_pidpath`), nil when unknown. A system call: only
    /// ``EventSourceProcesses``'s read calls it, on the table's own queue, never on the key path.
    nonisolated static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(cString: buffer)
    }
}

/// The strict check for a grant made on this Mac's own screen (the join consent sheet's Allow): only
/// input from the HID system counts. The event's source pid (`kCGEventSourceUnixProcessID`) must be 0 or
/// the WindowServer's, and its source state (`kCGEventSourceStateID`) the HID system's. So a click any
/// other process posts (CGEventPost, CGEventPostToPid, SkyLight's SLEventPostToPid: the cmux-cua helper
/// and `cmux-cua serve` post this way, and so can an agent's script), this process's own (DEBUG
/// automation included), and the Apple services the agent pane accepts (Screen Sharing, Universal
/// Control, the Accessibility Keyboard) never count here.
///
/// Limits: both fields are read from the event as it arrives. A poster's private or combined-session
/// source is refused, but a poster that makes a HID-state source (the cmux-cua helper does) matches on
/// the state, so the pid is what refuses it. Whether the window server overwrites a source pid that a
/// poster sets itself is not documented; this check takes the field as it arrives.
public struct PersonInputCheck: Sendable {
    static let windowServer = "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/Resources/WindowServer"

    private let sources: EventSourceProcesses

    /// A check that reads the posting processes' paths from `sources` (`AppServices.personInput.sources`).
    public nonisolated init(sources: EventSourceProcesses) { self.sources = sources }

    /// Whether `event` is the person's own input from the HID system.
    @MainActor public func isPerson(_ event: NSEvent) -> Bool { // perf-hot: 2us key-dispatch (every key and mouse event of the app, PersonInputLedger)
        guard let cgEvent = event.cgEvent,
              cgEvent.getIntegerValueField(.eventSourceStateID) == Int64(CGEventSourceStateID.hidSystemState.rawValue) else { return false }
        let source = cgEvent.getIntegerValueField(.eventSourceUnixProcessID)
        if source == 0 { return true }
        guard source > 0, source != Int64(EventSourceProcesses.ownPID), let pid = pid_t(exactly: source) else { return false }
        return sources.path(of: pid) == Self.windowServer
    }
}

/// The app's latest key or mouse input and whether ``PersonInputCheck`` calls it the person's, so a grant
/// a page makes (Settings > Devices' join consent switches) can tell whether the gesture behind it was
/// the HID system's: a page sees only that some real event reached it, not who posted it. A local event
/// monitor sees every key and mouse event the app dispatches, from either page engine, before the page.
/// Started once at launch and stopped with ``stop()`` (the app keeps it for its whole run).
@MainActor public final class PersonInputLedger {
    /// What a page counts as its gesture (``PageWKWebView``'s key and mouse events), and more.
    public static let types: NSEvent.EventTypeMask = [.leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
                                                      .otherMouseDown, .otherMouseUp, .keyDown, .keyUp]
    /// Events that are no gesture but still name their poster: each queues the read of a process the
    /// table does not hold yet (``EventSourceProcesses/prime(_:)``), so a remote session's mouse moves
    /// fill the table before its first click.
    public static let primingTypes: NSEvent.EventTypeMask = [.mouseMoved, .scrollWheel, .rightMouseDragged, .otherMouseDragged,
                                                             .flagsChanged]
    /// The latest input: its `timestamp` (system uptime) and whether it was the person's.
    public private(set) var last: (uptime: TimeInterval, person: Bool)?
    private let check: @MainActor (NSEvent) -> Bool
    /// The app's one table of the processes that post input, which the priming events fill. The composition
    /// root builds it with the ledger (`AppServices.personInput`) and hands it to every other person check
    /// (``PersonInputCheck``, each agent pane through ``AgentPaneShared``).
    public let sources: EventSourceProcesses
    /// The app's one "Computer use can act as me" grant (``AgentPaneActAsMe``), which every agent pane judges
    /// posted input by; its consent card reads the person's click with ``PersonInputCheck`` over `sources`.
    public let actAsMe: AgentPaneActAsMe
    /// The app's host marks of its agent pages (``AgentPaneHostMarks``): each agent pane gets them through
    /// ``AgentPaneShared``, the key router says its app actions to them, and this ledger's monitor gives them each scroll.
    public let hostMarks = AgentPaneHostMarks()
    private var monitor: Any?

    /// `sources`: the table the priming events fill (tests that pass none get their own); `actAsMe`: the
    /// grant (tests get one of their own, off and kept in memory).
    public init(check: @escaping @MainActor (NSEvent) -> Bool, sources: EventSourceProcesses = EventSourceProcesses(),
                actAsMe: AgentPaneActAsMe = AgentPaneActAsMe()) {
        self.check = check
        self.sources = sources
        self.actAsMe = actAsMe
    }

    /// The ledger of ``PersonInputCheck`` over `sources` (`AppServices.personInput`), with the app's grant.
    public convenience init(sources: EventSourceProcesses) {
        let check = PersonInputCheck(sources: sources)
        self.init(check: { check.isPerson($0) }, sources: sources, actAsMe: .app())
    }

    public func start() {
        actAsMe.start(check: PersonInputCheck(sources: sources))
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: Self.types.union(Self.primingTypes)) { [weak self] event in
            // AppKit calls a local monitor on the main thread; anywhere else, nothing is recorded, so no
            // grant is backed (fail closed).
            guard Thread.isMainThread else { return event }
            // main-proof: guarded by Thread.isMainThread above (AppKit calls local monitors on main; it records before the page sees the event)
            MainActor.assumeIsolated { self?.observe(event) }
            return event
        }
    }

    public func stop() {
        actAsMe.stop()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// One event the monitor saw: a gesture type is recorded; any other queues its poster's read.
    public func observe(_ event: NSEvent) { // perf-hot: 2us key-dispatch (every key and mouse event of the app, mouse moves included)
        if Self.types.contains(NSEvent.EventTypeMask(type: event.type)) {
            record(event)
        } else if let pid = AgentPanePersonInput.postingPID(event) {
            sources.prime(pid)
        }
        if event.type == .scrollWheel { hostMarks.scrolled(event, in: event.window, at: event.locationInWindow) }
    }

    /// SECURITY: whether `event` is the person's own input, by the ledger's check (the app's ledger:
    /// ``PersonInputCheck``, the strict HID-system check a consent prompt's Allow takes).
    public func isPerson(_ event: NSEvent) -> Bool { check(event) }

    public func record(_ event: NSEvent) {
        last = (event.timestamp > 0 ? event.timestamp : ProcessInfo.processInfo.systemUptime, check(event))
    }

    /// SECURITY: the page gesture at `uptime` is the person's own: the app's latest input is the person's,
    /// at or before it (within a second, as a page keeps a gesture), and no input of anyone else's came
    /// after it. A click another process posts, even right after one of the person's, backs nothing.
    /// ``backs(_:)`` now: the person's own input is the app's latest, within the last second.
    public var backsNow: Bool { backs(ProcessInfo.processInfo.systemUptime) }

    /// ``backsNow`` for a control that may be a menu: menu tracking hides its events from the monitor, so
    /// `event`, the one AppKit dispatches with the choice, counts too, by the same check, within the same
    /// second, and only with no input of anyone else's after it. An Accessibility press comes with no event
    /// of its own.
    public func backsChoice(_ event: NSEvent?) -> Bool {
        if backsNow { return true }
        guard let event, Self.types.contains(NSEvent.EventTypeMask(type: event.type)), check(event) else { return false }
        if let last, !last.person, last.uptime >= event.timestamp { return false }
        let age = ProcessInfo.processInfo.systemUptime - event.timestamp
        return age >= -0.001 && age <= 1
    }

    public func backs(_ uptime: TimeInterval) -> Bool {
        guard let last, last.person else { return false }
        return last.uptime <= uptime + 0.001 && uptime - last.uptime <= 1
    }
}
