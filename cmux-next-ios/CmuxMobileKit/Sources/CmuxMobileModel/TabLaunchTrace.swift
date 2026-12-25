import Foundation
#if canImport(OSLog)
import OSLog
#endif

/// A new tab's launch, step by step, from the New Tab pick to what the person waits for: the
/// tab on screen, the Mac's tab, and for an agent chat its first message read by the agent.
/// Each step is logged once per launch as
/// `launch-trace <launch> <kind> <step> +<ms since the pick>[ <detail>]` (subsystem
/// `dev.cmux.mobile`, category `launch-trace`); `scripts/cmux-next/ios-tab-launch-bench.py`
/// reads these lines from a real phone, and verify/tab-launch-speed.md lists the steps.
///
/// The steps, in the order a chat takes them:
/// - `pick`: the New Tab menu's pick (``begin(_:kind:)``)
/// - `visible`: the tab is this phone's active tab, its page drawn on the next frame
/// - `mac_created`: the Mac answered the create with its tab's id
/// - `mac_listed`: the phone has the Mac's tab (its list names it)
/// - `bound`: the Mac's tab took the local tab's place
/// - `send`: the person sent the first message
/// - `prewarm`: the phone asked the Mac to warm the chat's agent (`detail`: the Mac's answer)
/// - `start_asked` / `start_reply`: the Mac's start of the chat (`detail`: the daemon's `timings_ms`)
/// - `prompt_written`: the first message went to the Mac's chat
/// - `mac_recorded`: the Mac recorded it (its `user_message`)
/// - `turn_started`: the Mac handed it to the agent
/// - `agent_read`: the agent's first output for it (a thought, a message, a tool call)
///
/// A step can name the launch by any id it was given (``alias(_:to:)``): the local tab's, the
/// Mac's tab's, the chat's session. Cost is constant: a few dictionary writes per step.
public final class TabLaunchTrace: @unchecked Sendable {
    public static let shared = TabLaunchTrace()

    #if canImport(OSLog)
    private static let log = Logger(subsystem: "dev.cmux.mobile", category: "launch-trace")
    #endif

    private struct Launch {
        var kind: String
        var start: TimeInterval
        var steps: [String: Int] = [:]
    }

    private let lock = NSLock()
    private var launches: [String: Launch] = [:]
    private var aliases: [String: String] = [:]
    private let now: @Sendable () -> TimeInterval

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    /// A pick opened launch `id` (the local tab's id) of `kind` (`agent`, `terminal`, `browser`, ...).
    public func begin(_ id: String, kind: String) {
        lock.lock()
        launches[id] = Launch(kind: kind, start: now())
        // A launch's history stays bounded: the oldest launches go past 32.
        if launches.count > 32, let oldest = launches.min(by: { $0.value.start < $1.value.start })?.key {
            launches[oldest] = nil
            aliases = aliases.filter { $0.value != oldest }
        }
        lock.unlock()
        mark(id, "pick")
    }

    /// `other` (the Mac's tab id, the chat's session id) names launch `id` from now on.
    public func alias(_ other: String, to id: String) {
        lock.lock()
        defer { lock.unlock() }
        let root = aliases[id] ?? id
        guard launches[root] != nil, other != root else { return }
        aliases[other] = root
    }

    /// Whether `id` names a launch this trace follows.
    public func follows(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return launches[aliases[id] ?? id] != nil
    }

    /// Step `step` of the launch `id` names, once; nothing for an id no launch has.
    /// Returns the ms since the pick when it was taken now.
    @discardableResult
    public func mark(_ id: String, _ step: String, detail: String? = nil) -> Int? {
        lock.lock()
        let root = aliases[id] ?? id
        guard var launch = launches[root], launch.steps[step] == nil else {
            lock.unlock()
            return nil
        }
        let ms = Int(((now() - launch.start) * 1000).rounded())
        launch.steps[step] = ms
        launches[root] = launch
        lock.unlock()
        let line = "launch-trace \(root) \(launch.kind) \(step) +\(ms)" + (detail.map { " \($0)" } ?? "")
        #if canImport(OSLog)
        Self.log.notice("\(line, privacy: .public)")
        #endif
        #if DEBUG
        // The bench reads the app's console too (`devicectl device process launch --console`).
        print(line)
        #endif
        return ms
    }

    /// Step `step` of the newest launch (of `kind`, when named) that has not taken it, for a layer
    /// that knows no id of the launch (the Mac's create answer, a terminal's first frame). Only
    /// launches picked in the last 60 s count, so a later frame of an old tab marks nothing.
    @discardableResult
    public func markLatest(kind: String? = nil, _ step: String, detail: String? = nil) -> Int? {
        lock.lock()
        let since = now() - 60
        let newest = launches
            .filter { (kind == nil || $0.value.kind == kind) && $0.value.steps[step] == nil && $0.value.start >= since }
            .max { $0.value.start < $1.value.start }?.key
        lock.unlock()
        return newest.flatMap { mark($0, step, detail: detail) }
    }

    /// The steps taken so far for the launch `id` names, in ms since its pick.
    public func steps(_ id: String) -> [String: Int] {
        lock.lock()
        defer { lock.unlock() }
        return launches[aliases[id] ?? id]?.steps ?? [:]
    }
}

extension TabLaunchTrace {
    /// The step an acpmux record of `kind` is for a chat's first message: the Mac's record of it,
    /// its hand-off to the agent, and the agent's first output. Nil for any other record.
    public static func step(ofRecord kind: String) -> String? {
        switch kind {
        case "user_message": "mac_recorded"
        case "turn_started": "turn_started"
        case "agent_thought_chunk", "agent_message_chunk", "agent_message", "tool_call": "agent_read"
        default: nil
        }
    }
}
