public import AppKit
public import CmuxNextCompat
import CmuxNextDesign
import Darwin

/// What the memory pressure toast asks of the app (`AppServices+MemoryPressureHost`).
@MainActor
public protocol MemoryPressureToastHost: AnyObject {
    /// The sampler of every tab's processes (the Task Manager's and the hover cards').
    var memoryResourceSource: any ResourceSampleSource { get }
    /// The pids of cmux's daemons on this Mac: cmux's own, though no tab lists them.
    var memoryLocalDaemonPIDs: Set<Int32> { get }
    /// The window the toast shows in: the active one.
    var memoryToastWindow: NSWindow? { get }
    /// The shown name of the workspace that holds `tabID`.
    func memoryWorkspaceName(ofTab tabID: String) -> String?
    /// Reveals `tabID` (`tab.focus`).
    func memoryRevealTab(_ tabID: String)
}

/// The memory pressure toast (CMUX-1240), bottom leading in the active window: when macOS reports memory
/// pressure, it says how much memory cmux itself uses and how much the programs that run in it use (shells,
/// builds, language servers, agents), by program and workspace. macOS charges those programs to cmux (one
/// resource coalition), so its out-of-memory dialog and Activity Monitor name cmux for a build in a terminal;
/// the toast says which is which. Stop asks the largest program group to quit (SIGTERM, Activity Monitor's
/// Quit) after the person clicks; Show reveals the tab that holds it.
///
/// Event-driven: one sample when the level rises (``MemoryPressureEvents``), one more when Stop is clicked, so
/// Stop ends what runs then, never a pid the first sample saw that was reused since. A level shown once is not
/// shown again until the level falls back to normal.
@MainActor
public final class MemoryPressureToast {
    static let toastID = "memory-pressure"

    private weak var host: (any MemoryPressureToastHost)?
    /// The highest level the toast answered in this spell; nil once the level is normal again.
    private var answered: MemoryPressureLevel?
    private var sampling: Task<Void, Never>?

    public init(host: any MemoryPressureToastHost) {
        self.host = host
    }

    /// Shows the toast on each raised level `events` hands over. The registration keeps this toast.
    public func follow(_ events: MemoryPressureEvents) -> MainActorHandlerRegistration<MemoryPressureLevel> {
        events.observe { [self] level in levelChanged(level) }
    }

    private func levelChanged(_ level: MemoryPressureLevel) {
        guard level != .normal else {
            answered = nil
            sampling?.cancel()
            return
        }
        // Once per spell, and again only when it worsens (warning, then critical).
        guard answered == nil || (answered == .warning && level == .critical) else { return }
        answered = level
        show(level: level)
    }

    /// Samples every tab once and shows the toast (also `debug.memory_pressure_toast`).
    public func show(level: MemoryPressureLevel) {
        sampling?.cancel()
        // task-owner: one sample for one pressure reading; a newer reading cancels it
        sampling = Task { [self] in
            guard let breakdown = await breakdown(), !Task.isCancelled else { return }
            present(breakdown, level: level)
        }
    }

    /// Every tab's processes and cmux's daemons, sampled now; nil when the app is gone.
    private func breakdown() async -> MemoryBreakdown? {
        guard let host else { return nil }
        let daemons = host.memoryLocalDaemonPIDs.sorted()
        var set = await host.memoryResourceSource.sample(.everything)
        for (key, sample) in await ProcessSample.sampleLocal(daemons) { set.samples[key] = sample }
        return MemoryBreakdown(set, alsoOwn: Set(daemons.map { ProcessKey(pid: $0) }))
    }

    private func present(_ breakdown: MemoryBreakdown, level: MemoryPressureLevel) {
        let named = breakdown.named()
        // Nothing worth naming: the programs in cmux are not what fills this Mac.
        guard let top = named.first, let host, let window = host.memoryToastWindow else { return }
        // Each group names its workspace (the one whose tab holds most of it), so the person sees where it runs.
        let parts = named.map { group in
            let text = MemoryPressureToastStrings.group(group.name, count: group.count, memory: ResourceFormat.memory(group.bytes))
            guard let tab = group.tabID, let workspace = host.memoryWorkspaceName(ofTab: tab) else { return text }
            return MemoryPressureToastStrings.group(text, in: workspace)
        }
        let message = MemoryPressureToastStrings.message(app: ResourceFormat.memory(breakdown.appBytes),
                                                        programs: ResourceFormat.memory(breakdown.programBytes),
                                                        groups: ListFormatter.localizedString(byJoining: parts))
        let stoppable = !top.stoppable.isEmpty
        let label = MemoryPressureToastStrings.group(top.name, count: top.stoppable.count)
        let show = CmuxToast.Action(title: MemoryPressureToastStrings.show)
        let toast = CmuxToast(id: Self.toastID, message: message, detail: MemoryPressureToastStrings.detail,
                              action: stoppable ? CmuxToast.Action(title: MemoryPressureToastStrings.stop(label)) : show,
                              secondaryAction: stoppable && top.tabID != nil ? show : nil,
                              duration: CmuxToast.untilClosed, tone: level == .critical ? .error : .warning,
                              oneWindow: true, cause: .background, placement: .bottomLeading)
        let handle = CmuxToastCenter.shared.show(toast, in: window)
        let name = top.name, tab = top.tabID
        let reveal: () -> Void = { [weak host] in if let tab { host?.memoryRevealTab(tab) } }
        if stoppable {
            handle.onAction = { [self] in stop(name, in: window) }
            handle.onSecondaryAction = reveal
        } else {
            handle.onAction = reveal
        }
    }

    /// Samples again and asks the processes named `name` that run in cmux now to quit. Each must pass Kill
    /// Process's rule (a running local process the app or a daemon started, never the app or a daemon).
    private func stop(_ name: String, in window: NSWindow) {
        // task-owner: one sample and one signal per click; it ends when the result toast shows
        Task { [self] in
            guard let breakdown = await breakdown(), let host else { return }
            let bundle = Bundle.main.bundleURL
            let policy = TaskManagerKillPolicy(appPID: getpid(), daemonPIDs: host.memoryLocalDaemonPIDs,
                                               bundlePath: bundle.pathExtension == "app" ? bundle.path : nil)
            let lineage = SystemProcessLineage(), signaler = SystemProcessSignaler()
            let keys = breakdown.groups.first { $0.name == name }?.stoppable ?? []
            let stopped = keys.filter { policy.refusal(for: $0, lineage: lineage) == nil && signaler.terminate($0.pid) }.count
            let label = MemoryPressureToastStrings.group(name, count: stopped)
            let message = stopped > 0 ? MemoryPressureToastStrings.stopped(label)
                : keys.isEmpty ? MemoryPressureToastStrings.notRunning(name) : MemoryPressureToastStrings.notStopped(name)
            _ = CmuxToastCenter.shared.show(CmuxToast(id: Self.toastID, message: message, tone: stopped > 0 ? .success : .neutral,
                                                      oneWindow: true, cause: .person, placement: .bottomLeading), in: window)
        }
    }
}

/// The memory pressure toast's text (Resources/Localizable.xcstrings).
enum MemoryPressureToastStrings {
    static func message(app: String, programs: String, groups: String) -> String {
        String(format: t("memoryPressure.toast.message", "cmux uses %1$@. Programs running in cmux use %2$@: %3$@."),
               app, programs, groups)
    }

    /// One program group: `rustc ×4 (48 GB)`, or `rustc (12 GB)` for one; without `memory`, `rustc ×4`.
    static func group(_ name: String, count: Int, memory: String? = nil) -> String {
        let counted = count > 1 ? String(format: t("memoryPressure.toast.count", "%1$@ ×%2$lld"), name, count) : name
        guard let memory else { return counted }
        return String(format: t("memoryPressure.toast.groupMemory", "%1$@ (%2$@)"), counted, memory)
    }

    /// A group and the workspace that holds most of it: `rustc ×4 (48 GB) in acpmux`.
    static func group(_ group: String, in workspace: String) -> String {
        String(format: t("memoryPressure.toast.groupIn", "%1$@ in %2$@"), group, workspace)
    }

    static var detail: String {
        t("memoryPressure.toast.detail",
          "macOS counts the programs you run in cmux terminals and agents as cmux. Stop asks them to quit, as Activity Monitor's Quit does.")
    }

    static func stop(_ group: String) -> String { String(format: t("memoryPressure.toast.stop", "Stop %@"), group) }
    static var show: String { t("memoryPressure.toast.show", "Show") }
    static func stopped(_ group: String) -> String { String(format: t("memoryPressure.toast.stopped", "Asked %@ to quit."), group) }
    static func notStopped(_ name: String) -> String {
        String(format: t("memoryPressure.toast.notStopped", "cmux could not stop %@."), name)
    }

    static func notRunning(_ name: String) -> String {
        String(format: t("memoryPressure.toast.notRunning", "%@ is no longer running."), name)
    }

    private static func t(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }
}
