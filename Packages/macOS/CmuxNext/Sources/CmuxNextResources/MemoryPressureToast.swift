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
    /// The window a toast shows in: the active one.
    var memoryToastWindow: NSWindow? { get }
    /// Shows `notice` in the sidebar's bottom-left card slot (where the update card shows) until the person answers or
    /// the caller is cancelled: `.some` with the clicked button's id (nil for the x); `.none` at once when no window
    /// shows its sidebar.
    func memoryAsk(_ notice: MemoryPressureNotice) async -> String??
    /// The shown name of the workspace that holds `tabID`.
    func memoryWorkspaceName(ofTab tabID: String) -> String?
    /// Reveals `tabID` (`tab.focus`).
    func memoryRevealTab(_ tabID: String)
}

/// The memory pressure notice (CMUX-1240), in the sidebar's bottom-left card slot where the update card shows (Lawrence
/// 2026-12-04: "we should show in bottom left like where we show the updates thing"); a toast when no window shows its
/// sidebar. When macOS reports memory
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

    /// Samples every tab once and shows the notice (also `debug.memory_pressure_toast`).
    public func show(level: MemoryPressureLevel) {
        sampling?.cancel()
        // task-owner: one sample and its card for one pressure reading; a newer reading or a normal level cancels
        // it, which takes the card away (a cancelled ask is answered nil)
        sampling = Task { [self] in
            guard let breakdown = await breakdown(), !Task.isCancelled else { return }
            await present(breakdown, level: level)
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

    private func present(_ breakdown: MemoryBreakdown, level: MemoryPressureLevel) async {
        let named = breakdown.named()
        // Nothing worth naming: the programs in cmux are not what fills this Mac.
        guard let top = named.first, let host else { return }
        // Each group names its workspace (the one whose tab holds most of it), so the person sees where it runs.
        let parts = named.map { group in
            let counted = MemoryPressureToastStrings.group(group.name, count: group.count)
            let placed = group.tabID.flatMap { host.memoryWorkspaceName(ofTab: $0) }.map { MemoryPressureToastStrings.group(counted, in: $0) }
            return MemoryPressureToastStrings.group(placed ?? counted, memory: Self.memory(group.bytes))
        }
        let app = Self.memory(breakdown.appBytes), programs = Self.memory(breakdown.programBytes)
        let stoppable = !top.stoppable.isEmpty
        let label = MemoryPressureToastStrings.group(top.name, count: top.stoppable.count)
        let name = top.name, tab = top.tabID
        let reveal: () -> Void = { [weak host] in if let tab { host?.memoryRevealTab(tab) } }
        // The sidebar's card: one line per program, Stop (the call to action) and Show.
        var actions: [MemoryPressureNotice.Action] = []
        if stoppable { actions.append(.init(id: "stop", title: MemoryPressureToastStrings.stop(label), prominent: true)) }
        if tab != nil { actions.append(.init(id: "show", title: MemoryPressureToastStrings.show, prominent: !stoppable)) }
        let notice = MemoryPressureNotice(id: "\(Self.toastID).\(UUID().uuidString)", title: MemoryPressureToastStrings.cardTitle,
                                          detail: MemoryPressureToastStrings.cardDetail(app: app, programs: programs),
                                          lines: parts, actions: actions, dismissLabel: MemoryPressureToastStrings.hide)
        if let answer = await host.memoryAsk(notice) {
            if answer == "stop", let window = host.memoryToastWindow { stop(name, in: window) }
            if answer == "show" { reveal() }
            return
        }
        // No window shows its sidebar: a toast in the active window.
        guard !Task.isCancelled, let window = host.memoryToastWindow else { return }
        let message = MemoryPressureToastStrings.message(app: app, programs: programs, top: parts[0])
        let show = CmuxToast.Action(title: MemoryPressureToastStrings.show)
        let toast = CmuxToast(id: Self.toastID, message: message, detail: MemoryPressureToastStrings.detail,
                              action: stoppable ? CmuxToast.Action(title: MemoryPressureToastStrings.stop(label)) : show,
                              secondaryAction: stoppable && tab != nil ? show : nil,
                              duration: CmuxToast.untilClosed, tone: level == .critical ? .error : .warning,
                              oneWindow: true, cause: .background)
        let handle = CmuxToastCenter.shared.show(toast, in: window)
        if stoppable {
            handle.onAction = { [self] in stop(name, in: window) }
            handle.onSecondaryAction = reveal
        } else {
            handle.onAction = reveal
        }
    }

    /// `2.4 GB` with a no-break space, so a wrapped line never leaves the unit apart from its number.
    private static func memory(_ bytes: UInt64) -> String {
        ResourceFormat.memory(bytes).replacingOccurrences(of: " ", with: "\u{00A0}")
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
                                                      oneWindow: true, cause: .person), in: window)
        }
    }
}

/// The memory pressure card the sidebar shows (the App makes it a `SidebarNoticeCard`; this module does not see the
/// sidebar): a title, a detail, one line per program and up to two buttons.
public struct MemoryPressureNotice: Sendable, Equatable {
    public struct Action: Sendable, Equatable {
        public var id: String
        public var title: String
        /// The call to action (filled).
        public var prominent: Bool
    }

    public var id: String
    public var title: String
    public var detail: String
    public var lines: [String]
    public var actions: [Action]
    /// The x's tooltip and VoiceOver label.
    public var dismissLabel: String
}

/// The memory pressure notice's text (Resources/Localizable.xcstrings).
enum MemoryPressureToastStrings {
    /// The toast (no sidebar shown): the programs' total, the largest group, cmux's own.
    static func message(app: String, programs: String, top: String) -> String {
        String(format: t("memoryPressure.toast.message",
                         "Memory is running low. Programs you\u{2019}re running in cmux are using %2$@, mostly %3$@. cmux itself is using %1$@."),
               app, programs, top)
    }

    /// One program group's name: `rustc ×4`, or `rustc` for one.
    static func group(_ name: String, count: Int) -> String {
        count > 1 ? String(format: t("memoryPressure.toast.count", "%1$@ ×%2$lld"), name, count) : name
    }

    /// A group and the workspace that holds most of it: `rustc ×4 in acpmux`.
    static func group(_ group: String, in workspace: String) -> String {
        String(format: t("memoryPressure.toast.groupIn", "%1$@ in %2$@"), group, workspace)
    }

    /// A group and its memory: `rustc ×4 in acpmux (48 GB)`.
    static func group(_ group: String, memory: String) -> String {
        String(format: t("memoryPressure.toast.groupMemory", "%1$@ (%2$@)"), group, memory)
    }

    static var cardTitle: String { t("memoryPressure.card.title", "Memory is running low") }

    /// The card's detail; the programs follow it, one per line.
    static func cardDetail(app: String, programs: String) -> String {
        String(format: t("memoryPressure.card.detail",
                         "Programs you\u{2019}re running in cmux are using %2$@. cmux itself is using %1$@."), app, programs)
    }

    static var hide: String { t("memoryPressure.card.hide", "Dismiss") }

    /// The toast's tooltip: why macOS names cmux for them.
    static var detail: String {
        t("memoryPressure.toast.detail", "Activity Monitor lists programs you start in cmux under cmux, even though they aren\u{2019}t part of it.")
    }

    static func stop(_ group: String) -> String { String(format: t("memoryPressure.toast.stop", "Quit %@"), group) }
    static var show: String { t("memoryPressure.toast.show", "Show") }
    static func stopped(_ group: String) -> String { String(format: t("memoryPressure.toast.stopped", "Asked %@ to quit."), group) }
    static func notStopped(_ name: String) -> String { String(format: t("memoryPressure.toast.notStopped", "Couldn\u{2019}t quit %@."), name) }
    static func notRunning(_ name: String) -> String { String(format: t("memoryPressure.toast.notRunning", "%@ already quit."), name) }

    private static func t(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }
}
