import CmuxSSHClipboardTrust
import CmuxCloud
import CmuxCloudBannerCore
import CmuxProductAnalytics
import CmuxCloudTui
import CmuxComputerUse
import CmuxCloudMachines
import AppKit
import CmuxAppKitSupportUI
import CmuxAuthRuntime
import CmuxBrowser
import CmuxCommandPalette
import CmuxPanes
import CmuxControlSocket
import CmuxSurfaceCatalogModel
import CmuxWindowing
import CmuxNotifications
import CmuxTerminalCore
import CmuxTerminal
import CmuxSettings
import CmuxSettingsUI
import CmuxSudoBroker
import CmuxSudoBrokerUI
import CmuxUpdater
import CmuxWorkspaces
import CmuxUpdaterUI
import SwiftUI
import Bonsplit
import CMUXAgentLaunch
import CoreServices
import CoreGraphics
import UserNotifications
import CMUXMobileCore
import Sentry
import WebKit
import Combine
import ObjectiveC.runtime
import Darwin
import CmuxFoundation
import CmuxSentryReporting
import CmuxSidebar
import CmuxGit
import os

private nonisolated let sudoApprovalLogger = Logger(
    subsystem: "com.cmuxterm.app",
    category: "SudoApproval"
)

private enum CmuxThemeNotifications {
    static let reloadConfig = Notification.Name("com.cmuxterm.themes.reload-config")
}

struct WorkspaceGroupNewWorkspaceTarget {
    let groupId: UUID
    let referenceWorkspaceId: UUID
    let placement: WorkspaceGroupNewPlacement
}

/// Owns debug-window coordinators at the application composition root.
@MainActor
final class CmuxDebugWindowsCoordinator {
    private let aboutTitlebarCoordinator: DebugWindowsCoordinator
#if DEBUG
    let cloudSidebarDebugSettings = CloudSidebarDebugSettings(defaults: .standard)
    lazy var cloudSidebarDebugLabController = CloudSidebarDebugLabWindowController(settings: cloudSidebarDebugSettings)
    private lazy var sidebarFooterIconBalanceController =
        SidebarFooterIconBalanceDebugWindowController(decorator: decorator)
#endif
    private weak var decorator: (any WindowDecorating)?

    init(decorator: (any WindowDecorating)?) {
        self.decorator = decorator
        self.aboutTitlebarCoordinator = DebugWindowsCoordinator(
            decorator: decorator,
            copyText: { text in
                _ = GhosttyApp.terminalPasteboard.writeString(
                    text,
                    to: .general
                )
            }
        )
    }

    var aboutTitlebarStore: AboutTitlebarDebugStore {
        aboutTitlebarCoordinator.aboutTitlebarStore
    }

    func showAboutTitlebarDebugWindow() {
        aboutTitlebarCoordinator.showAboutTitlebarDebugWindow()
    }

#if DEBUG
    func showSidebarFooterIconBalanceWindow() {
        sidebarFooterIconBalanceController.show()
    }
#endif
}

/// Short-lived helper that watches for the next workspace to appear in a
/// TabManager and joins it to a target group. Used by group `+` context-menu
/// actions whose underlying executor creates the workspace asynchronously
/// (cloudVM in particular launches `cmux vm base open` and returns immediately).
/// Subscribes to `tabManager.tabsPublisher` (the legacy Combine bridge fed by
/// every `tabs` mutation, regardless of whether a NotificationCenter event
/// fired) so VM workspaces, dropped attaches, or any other slow async path
/// is caught. Self-clears on first match, group disappearance, or a process
/// completion signal that either names the created workspace or reports launch
/// failure.
@MainActor
final class ConfiguredGroupActionAsyncWorkspaceObserver {
    static var pending: [ObjectIdentifier: ConfiguredGroupActionAsyncWorkspaceObserver] = [:]
    private let id = UUID()
    private weak var tabManager: TabManager?
    private let storedKey: ObjectIdentifier
    private let groupId: UUID
    private let placement: WorkspaceGroupNewPlacement
    private let referenceWorkspaceId: UUID?
    private var knownIds: Set<UUID>
    private var subscription: AnyCancellable?

    @discardableResult
    static func install(
        tabManager: TabManager,
        groupId: UUID,
        knownIds: Set<UUID>,
        placement: WorkspaceGroupNewPlacement,
        referenceWorkspaceId: UUID?
    ) -> UUID {
        let key = ObjectIdentifier(tabManager)
        pending[key]?.dispose()
        let watcher = ConfiguredGroupActionAsyncWorkspaceObserver(
            tabManager: tabManager,
            groupId: groupId,
            placement: placement,
            referenceWorkspaceId: referenceWorkspaceId,
            knownIds: knownIds
        )
        pending[key] = watcher
        watcher.subscription = tabManager.tabsPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak watcher] tabs in
                watcher?.checkForNewWorkspace(in: tabs)
            }
        return watcher.id
    }

    static func disposePending(tabManager: TabManager, observerId: UUID) {
        let key = ObjectIdentifier(tabManager)
        guard pending[key]?.id == observerId else { return }
        pending[key]?.dispose()
    }

    static func finishPending(tabManager: TabManager, observerId: UUID, workspaceId: UUID?) {
        let key = ObjectIdentifier(tabManager)
        guard let watcher = pending[key], watcher.id == observerId else { return }
        watcher.finish(workspaceId: workspaceId)
    }

    private init(
        tabManager: TabManager,
        groupId: UUID,
        placement: WorkspaceGroupNewPlacement,
        referenceWorkspaceId: UUID?,
        knownIds: Set<UUID>
    ) {
        self.tabManager = tabManager
        self.storedKey = ObjectIdentifier(tabManager)
        self.groupId = groupId
        self.placement = placement
        self.referenceWorkspaceId = referenceWorkspaceId
        self.knownIds = knownIds
    }

    private func checkForNewWorkspace(in tabs: [Workspace]) {
        guard let tabManager else { dispose(); return }
        guard tabManager.workspaceGroups.contains(where: { $0.id == groupId }) else {
            dispose()
            return
        }
        for tab in tabs where !knownIds.contains(tab.id) {
            tabManager.addWorkspaceToGroup(
                workspaceId: tab.id,
                groupId: groupId,
                placement: placement,
                referenceWorkspaceId: referenceWorkspaceId
            )
            dispose()
            return
        }
    }

    private func finish(workspaceId: UUID?) {
        defer { dispose() }
        guard let workspaceId, let tabManager else { return }
        guard tabManager.workspaceGroups.contains(where: { $0.id == groupId }) else { return }
        guard tabManager.tabs.contains(where: { $0.id == workspaceId }) else { return }
        tabManager.addWorkspaceToGroup(
            workspaceId: workspaceId,
            groupId: groupId,
            placement: placement,
            referenceWorkspaceId: referenceWorkspaceId
        )
    }

    private func dispose() {
        subscription?.cancel()
        subscription = nil
        // Remove by the key recorded at install time. The weak `tabManager`
        // may already be nil here (window closed mid-watch), and walking it
        // would silently leak the entry in the static `pending` dictionary
        // for the rest of the app session.
        Self.pending.removeValue(forKey: storedKey)
    }
}

#if DEBUG
enum CmuxTypingTiming {
    static let isEnabled: Bool = {
        let environment = ProcessInfo.processInfo.environment
        if environment["CMUX_TYPING_TIMING_LOGS"] == "1" || environment["CMUX_KEY_LATENCY_PROBE"] == "1" {
            return true
        }
        let defaults = UserDefaults.standard
        return defaults.bool(forKey: "cmuxTypingTimingLogs") || defaults.bool(forKey: "cmuxKeyLatencyProbe")
    }()
    static let isVerboseProbeEnabled: Bool = {
        let environment = ProcessInfo.processInfo.environment
        if environment["CMUX_KEY_LATENCY_PROBE"] == "1" {
            return true
        }
        return UserDefaults.standard.bool(forKey: "cmuxKeyLatencyProbe")
    }()
    private static let delayLogThresholdMs: Double = 6.0
    private static let durationLogThresholdMs: Double = 1.0

    @inline(__always)
    static func start() -> TimeInterval? {
        guard isEnabled else { return nil }
        return ProcessInfo.processInfo.systemUptime
    }

    @inline(__always)
    static func logEventDelay(path: String, event: NSEvent) {
        guard isEnabled else { return }
        guard event.timestamp > 0 else { return }
        let delayMs = max(0, (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000.0)
        guard shouldLog(delayMs: delayMs, elapsedMs: nil) else { return }
        cmuxDebugLog("typing.delay probe=\(path) delayMs=\(format(delayMs)) \(eventFields(event))")
    }

    @inline(__always)
    static func logDuration(path: String, startedAt: TimeInterval?, event: NSEvent? = nil, extra: String? = nil) {
        CmuxMainThreadTurnProfiler.endMeasure(path, startedAt: startedAt)
        guard let startedAt else { return }
        let elapsedMs = max(0, (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0)
        let delayMs: Double? = {
            guard let event, event.timestamp > 0 else { return nil }
            return max(0, (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000.0)
        }()
        guard shouldLog(delayMs: delayMs, elapsedMs: elapsedMs) else { return }
        var line = "typing.timing probe=\(path) elapsedMs=\(format(elapsedMs))"
        if let event {
            line += " \(eventFields(event))"
            if let delayMs {
                line += " delayMs=\(format(delayMs))"
            }
        }
        if let extra, !extra.isEmpty {
            line += " \(extra)"
        }
        cmuxDebugLog(line)
    }

    @inline(__always)
    static func logBreakdown(
        path: String,
        totalMs: Double,
        event: NSEvent? = nil,
        thresholdMs: Double = 2.0,
        parts: [(String, Double)],
        extra: String? = nil
    ) {
        guard isEnabled else { return }
        let delayMs: Double? = {
            guard let event, event.timestamp > 0 else { return nil }
            return max(0, (ProcessInfo.processInfo.systemUptime - event.timestamp) * 1000.0)
        }()
        let hasSlowPart = parts.contains { $0.1 >= thresholdMs }
        guard isVerboseProbeEnabled || totalMs >= thresholdMs || hasSlowPart || (delayMs ?? 0) >= delayLogThresholdMs else {
            return
        }
        var line = "typing.phase probe=\(path) totalMs=\(format(totalMs))"
        if let event {
            line += " \(eventFields(event))"
        }
        if let delayMs {
            line += " delayMs=\(format(delayMs))"
        }
        for (name, value) in parts where isVerboseProbeEnabled || value >= 0.05 {
            line += " \(name)=\(format(value))"
        }
        if let extra, !extra.isEmpty {
            line += " \(extra)"
        }
        cmuxDebugLog(line)
    }

    @inline(__always)
    private static func eventFields(_ event: NSEvent) -> String {
        "eventType=\(event.type.rawValue) keyCode=\(event.keyCode) mods=\(event.modifierFlags.rawValue) repeat=\(event.isARepeat ? 1 : 0)"
    }

    @inline(__always)
    private static func shouldLog(delayMs: Double?, elapsedMs: Double?) -> Bool {
        if isVerboseProbeEnabled {
            return true
        }
        if let delayMs, delayMs >= delayLogThresholdMs {
            return true
        }
        if let elapsedMs, elapsedMs >= durationLogThresholdMs {
            return true
        }
        return false
    }

    @inline(__always)
    private static func format(_ value: Double) -> String {
        String(format: "%.2f", value)
    }
}

final class CmuxMainRunLoopStallMonitor {
    static let shared = CmuxMainRunLoopStallMonitor()

    private let thresholdMs: Double = 8.0
    private var observer: CFRunLoopObserver?
    private var installed = false
    private var lastActivity: CFRunLoopActivity?
    private var lastTimestamp: TimeInterval?

    private init() {}

    func installIfNeeded() {
        guard CmuxTypingTiming.isEnabled else { return }
        guard !installed else { return }

        var context = CFRunLoopObserverContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        observer = CFRunLoopObserverCreate(
            kCFAllocatorDefault,
            CFRunLoopActivity.allActivities.rawValue,
            true,
            CFIndex.max,
            { _, activity, info in
                guard let info else { return }
                let monitor = Unmanaged<CmuxMainRunLoopStallMonitor>.fromOpaque(info).takeUnretainedValue()
                monitor.handle(activity: activity)
            },
            &context
        )

        guard let observer else { return }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        installed = true
    }

    private func handle(activity: CFRunLoopActivity) {
        let now = ProcessInfo.processInfo.systemUptime
        defer {
            lastActivity = activity
            lastTimestamp = now
        }

        guard let lastActivity, let lastTimestamp else { return }
        let elapsedMs = max(0, (now - lastTimestamp) * 1000.0)
        guard elapsedMs >= thresholdMs else { return }
        if lastActivity == .beforeWaiting && activity == .afterWaiting {
            return
        }

        let mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain()).map { String(describing: $0) } ?? "nil"
        let firstResponder = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let currentEvent = NSApp.currentEvent.map {
            "eventType=\($0.type.rawValue) keyCode=\($0.keyCode) mods=\($0.modifierFlags.rawValue)"
        } ?? "event=nil"
        cmuxDebugLog(
            "runloop.stall gapMs=\(String(format: "%.2f", elapsedMs)) prev=\(label(for: lastActivity)) " +
            "next=\(label(for: activity)) mode=\(mode) firstResponder=\(firstResponder) \(currentEvent)"
        )
    }

    private func label(for activity: CFRunLoopActivity) -> String {
        switch activity {
        case .entry:
            return "entry"
        case .beforeTimers:
            return "beforeTimers"
        case .beforeSources:
            return "beforeSources"
        case .beforeWaiting:
            return "beforeWaiting"
        case .afterWaiting:
            return "afterWaiting"
        case .exit:
            return "exit"
        default:
            return "unknown(\(activity.rawValue))"
        }
    }
}

final class CmuxMainThreadTurnProfiler {
    static let shared = CmuxMainThreadTurnProfiler()

    private struct BucketStats {
        var count: Int = 0
        var totalMs: Double = 0
        var maxMs: Double = 0
    }

    private let trackedThresholdMs: Double = 3.0
    private let countThreshold: Int = 16
    private var observer: CFRunLoopObserver?
    private var installed = false
    private var turnStart: TimeInterval?
    private var buckets: [String: BucketStats] = [:]

    private init() {}

    @inline(__always)
    static func endMeasure(_ bucket: String, startedAt: TimeInterval?) {
        guard let startedAt, CmuxTypingTiming.isEnabled, Thread.isMainThread else { return }
        let elapsedMs = max(0, (ProcessInfo.processInfo.systemUptime - startedAt) * 1000.0)
        shared.record(bucket: bucket, elapsedMs: elapsedMs, count: 1)
    }

    func installIfNeeded() {
        guard CmuxTypingTiming.isEnabled else { return }
        guard !installed else { return }

        var context = CFRunLoopObserverContext(
            version: 0,
            info: Unmanaged.passUnretained(self).toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        observer = CFRunLoopObserverCreate(
            kCFAllocatorDefault,
            CFRunLoopActivity.allActivities.rawValue,
            true,
            CFIndex.max,
            { _, activity, info in
                guard let info else { return }
                let profiler = Unmanaged<CmuxMainThreadTurnProfiler>.fromOpaque(info).takeUnretainedValue()
                profiler.handle(activity: activity)
            },
            &context
        )

        guard let observer else { return }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        installed = true
    }

    private func handle(activity: CFRunLoopActivity) {
        let now = ProcessInfo.processInfo.systemUptime
        switch activity {
        case .entry, .afterWaiting:
            turnStart = now
            buckets.removeAll(keepingCapacity: true)
        case .beforeWaiting, .exit:
            flushTurn(at: now, nextActivity: activity)
        default:
            break
        }
    }

    private func record(bucket: String, elapsedMs: Double, count: Int) {
        if turnStart == nil {
            turnStart = ProcessInfo.processInfo.systemUptime
        }
        var stats = buckets[bucket, default: BucketStats()]
        stats.count += count
        stats.totalMs += elapsedMs
        stats.maxMs = max(stats.maxMs, elapsedMs)
        buckets[bucket] = stats
    }

    private func flushTurn(at now: TimeInterval, nextActivity: CFRunLoopActivity) {
        defer {
            turnStart = nil
            buckets.removeAll(keepingCapacity: true)
        }

        guard let turnStart else { return }
        guard !buckets.isEmpty else { return }

        let turnMs = max(0, (now - turnStart) * 1000.0)
        let trackedMs = buckets.values.reduce(0) { $0 + $1.totalMs }
        let totalCount = buckets.values.reduce(0) { $0 + $1.count }
        guard trackedMs >= trackedThresholdMs || totalCount >= countThreshold else { return }

        let mode = CFRunLoopCopyCurrentMode(CFRunLoopGetMain()).map { String(describing: $0) } ?? "nil"
        let firstResponder = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let eventSummary = NSApp.currentEvent.map {
            "eventType=\($0.type.rawValue) keyCode=\($0.keyCode) mods=\($0.modifierFlags.rawValue)"
        } ?? "event=nil"
        let bucketSummary = buckets
            .sorted {
                if abs($0.value.totalMs - $1.value.totalMs) > 0.01 {
                    return $0.value.totalMs > $1.value.totalMs
                }
                return $0.value.count > $1.value.count
            }
            .prefix(8)
            .map { key, value in
                if value.totalMs > 0.05 || value.maxMs > 0.05 {
                    return "\(key)=\(value.count)/\(String(format: "%.2f", value.totalMs))/\(String(format: "%.2f", value.maxMs))"
                }
                return "\(key)=\(value.count)"
            }
            .joined(separator: " ")

        cmuxDebugLog(
            "main.turn.work turnMs=\(String(format: "%.2f", turnMs)) trackedMs=\(String(format: "%.2f", trackedMs)) totalCount=\(totalCount) " +
            "next=\(label(for: nextActivity)) mode=\(mode) firstResponder=\(firstResponder) \(eventSummary) " +
            "\(bucketSummary)"
        )
    }

    private func label(for activity: CFRunLoopActivity) -> String {
        switch activity {
        case .entry:
            return "entry"
        case .beforeTimers:
            return "beforeTimers"
        case .beforeSources:
            return "beforeSources"
        case .beforeWaiting:
            return "beforeWaiting"
        case .afterWaiting:
            return "afterWaiting"
        case .exit:
            return "exit"
        default:
            return "unknown(\(activity.rawValue))"
        }
    }
}
#endif
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate, NSMenuItemValidation, NSMenuDelegate, CmuxConfigStoreReloadEnvironment {
    nonisolated(unsafe) static var shared: AppDelegate?
    let cloudBannerDismissalStore: CloudBannerDismissalStore
    /// Composition-root owner for the persisted per-SSH-machine clipboard-write policy.
    let sshClipboardWriteTrustStore: SSHClipboardWriteTrustStore
    private(set) var devicesRegistry: DeviceSurfaceProviderRegistry?
    /// Stateless control-socket syscall layer (CmuxControlSocket); composition-root owned.
    nonisolated let socketTransport = SocketTransport()
    nonisolated let processSnapshotService = CmuxTopProcessSnapshot.makeProcessSnapshotService()
    /// Owns the About Titlebar Debug subsystem (CmuxAppKitSupportUI); composition-root
    /// owned and created lazily so the window-decoration seam can point back at `self`.
    lazy var debugWindowsCoordinator = CmuxDebugWindowsCoordinator(decorator: self)
    /// About Titlebar Debug options store, applied by the About/Acknowledgments windows.
    var aboutTitlebarDebugStore: AboutTitlebarDebugStore { debugWindowsCoordinator.aboutTitlebarStore }
    /// Coordinates remote tmux (`ssh … tmux -CC`) mirroring; composition-root owned.
    let remoteTmuxController = RemoteTmuxController()
    lazy var sshTuiWorkspaceCoordinator = SSHTuiWorkspaceCoordinator(
        catalog: SurfaceCatalog.shared,
        clientURL: { CloudTuiClientPaths.clientURL() },
        paths: CloudTuiClientPaths(),
        sshClipboardWriteTrustStore: sshClipboardWriteTrustStore
    )
    /// Owns every main-window registration, recovery, and close phase.
    let mainWindowLifecycleCoordinator = MainWindowLifecycleCoordinator()
    /// Owns the process-scoped idle-sleep assertion shared by every local and
    /// mobile entrypoint.
    let caffeineController = CaffeineController()
    /// Composition-root lifetime owner shared by every window's font-size
    /// queue. Window coordinators receive this dependency explicitly; no
    /// coordinator reaches back through `AppDelegate.shared`.
    let workspaceTerminalFontSizeArbiter =
        WorkspaceTerminalFontSizeArbiter()
    /// Owns the one process-local Vault drag capability registry.
    let sessionDragRegistry = SessionDragRegistry()
    /// Owns pane-transfer capabilities shared by every window, workspace, and Dock.
    private var tabDragTransferRegistryStorage: TabDragTransferRegistry?
    var tabDragTransferRegistry: TabDragTransferRegistry {
        if let tabDragTransferRegistryStorage {
            return tabDragTransferRegistryStorage
        }
        let registry = TabDragTransferRegistry()
        tabDragTransferRegistryStorage = registry
        return registry
    }
    /// Caches live pane-transfer resolution for pointer hit-testing paths.
    lazy var liveTabDragCapabilityResolver = LiveTabDragCapabilityResolver(
        registryProvider: { [weak self] in self?.tabDragTransferRegistry }
    )
    private let systemAppearanceObserver = SystemAppearanceObserver()
    /// Resolves `app.accentColor` once per change. Window roots, the sidebar
    /// snapshot and AppKit chrome read ``accentColor`` from here.
    let accentColorObserver = CmuxAccentColorObserver()
    /// The resolved cmux accent for chrome drawing.
    var accentColor: CmuxAccentColor { accentColorObserver.current }
    private static let reloadConfigurationMenuItemIdentifier = NSUserInterfaceItemIdentifier("com.cmux.reloadConfiguration")
    private static let cachedIsRunningUnderXCTest = MacSentryStartupPolicy.isRunningUnderXCTest(
        environment: ProcessInfo.processInfo.environment
    )
    private var isRunningUnderXCTestCached: Bool {
        Self.cachedIsRunningUnderXCTest
    }
    /// Bridges the Mac host's transport diagnostic ring into Sentry
    /// (breadcrumbs, structured logs, throttled failure events with the ring
    /// export attached). Created after `SentrySDK.start`; delivery no-ops when
    /// the SDK is off.
    private var transportSentryReporter: TransportSentryReporter?
    private let cmuxThemePreviewReloadScheduler = MainActorDeferredActionScheduler()
    private let connectivityInvalidationSubscriberCoordinator = ConnectivityInvalidationSubscriberCoordinator()
    let workspacePresenceController = WorkspacePresenceController()
    private let sudoApprovalCoordinator: SudoApprovalCoordinator?

    @MainActor
    final class MainWindowContext {
        let windowId: UUID
        let tabManager: TabManager
        let sidebarState: SidebarState
        let sidebarSelectionState: SidebarSelectionState
        var fileExplorerState: FileExplorerState?
        let keyboardFocusCoordinator: MainWindowFocusController
        var cmuxConfigStore: CmuxConfigStore?
        var closeObserver: WindowCloseObserver?
        weak var window: NSWindow?
        /// Per-window Dock owned by this context and torn down with it.
        var windowDock: DockSplitStore?
        private let workspaceTerminalFontSizeArbiter:
            WorkspaceTerminalFontSizeArbiter
        /// Window-scoped font-size queue. Requests contain stable workspace ids;
        /// teardown cancels the queue before any surface owner is released.
        lazy var workspaceTerminalFontSizeCoordinator =
            WorkspaceTerminalFontSizeCoordinator(
                tabManager: tabManager,
                arbiter: workspaceTerminalFontSizeArbiter
            )
#if DEBUG
        var debugWorkspaceTerminalFontSizeEnqueueResultOverride: Bool?
#endif

        init(
            windowId: UUID,
            tabManager: TabManager,
            sidebarState: SidebarState,
            sidebarSelectionState: SidebarSelectionState,
            fileExplorerState: FileExplorerState?,
            cmuxConfigStore: CmuxConfigStore?,
            window: NSWindow?,
            workspaceTerminalFontSizeArbiter:
                WorkspaceTerminalFontSizeArbiter
        ) {
            self.windowId = windowId
            self.tabManager = tabManager
            self.sidebarState = sidebarState
            self.sidebarSelectionState = sidebarSelectionState
            self.fileExplorerState = fileExplorerState
            self.cmuxConfigStore = cmuxConfigStore
            self.window = window
            self.workspaceTerminalFontSizeArbiter =
                workspaceTerminalFontSizeArbiter
            self.keyboardFocusCoordinator = MainWindowFocusController(
                windowId: windowId,
                window: window,
                tabManager: tabManager,
                fileExplorerState: fileExplorerState
            )
        }
    }

    struct ScriptableMainWindowState {
        let windowId: UUID
        let tabManager: TabManager
        let window: NSWindow?
    }

    /// Lifted to ``CmuxWindowing/SessionDisplayGeometry``; aliased so existing
    /// `AppDelegate.SessionDisplayGeometry` references stay source-identical.
    typealias SessionDisplayGeometry = CmuxWindowing.SessionDisplayGeometry

    struct PersistedWindowGeometry: Codable, Sendable {
        let version: Int
        let frame: SessionRectSnapshot
        let display: SessionDisplaySnapshot?
    }

    nonisolated static let persistedWindowGeometrySchemaVersion = 2
    private nonisolated static let persistedWindowGeometryDefaultsKey = SessionSnapshotPersistenceWriter.persistedWindowGeometryDefaultsKey
#if DEBUG
    nonisolated static var debugPersistedWindowGeometryDefaultsKey: String { persistedWindowGeometryDefaultsKey }

    private nonisolated static func forgetPersistedWindowGeometryForTestProcess() {
        UserDefaults.standard.removeObject(forKey: persistedWindowGeometryDefaultsKey)
        removeLegacyPersistedWindowGeometry()
    }
#endif

    weak var tabManager: TabManager?
    weak var notificationStore: TerminalNotificationStore?
    weak var sidebarState: SidebarState?
#if DEBUG
    private(set) var pullRequestProbeService = PullRequestProbeService(debugLog: { cmuxDebugLog($0) })
#else
    private(set) var pullRequestProbeService = PullRequestProbeService()
#endif

    /// Notification jump/open navigation, extracted into `CmuxNotifications`. `AppDelegate` is the
    /// composition root: it conforms to every seam (see `AppDelegate+NotificationNavSeams.swift`)
    /// and injects itself. Built lazily because the seams read late-bound state (`notificationStore`,
    /// `mainWindowContexts`) that is `nil` until startup wiring completes; the seam contracts already
    /// degrade to empty/no-op when that state is absent. Performs notification click actions
    /// (currently reveal-in-Finder). The path-resolution logic lives in the package; `AppDelegate`
    /// only supplies the `NSWorkspace`/`FileManager` side effect through `FinderRevealing`. The single
    /// instance is shared by both the navigation coordinator and the `UNUserNotificationCenter`
    /// delivery coordinator. Weak-owner adapter that satisfies every notification-nav seam by
    /// forwarding to `AppDelegate` helpers. The coordinator and click performer strong-ref this
    /// adapter; the adapter weak-refs `AppDelegate`, so there is no `AppDelegate → coordinator →
    /// AppDelegate` retain cycle (which would pin the app-host test instance). See `AppDelegate+NotificationNavSeams.swift`.
    lazy var notificationNavSeams = NotificationNavSeamAdapter(owner: self)
    lazy var notificationClickPerformer = NotificationClickPerformer(finder: notificationNavSeams)
    lazy var notificationNavigation: NotificationNavigationCoordinator =
        NotificationNavigationCoordinator(
            store: notificationNavSeams,
            windows: notificationNavSeams,
            unreadTargeting: notificationNavSeams,
            openRouting: notificationNavSeams,
            clickRouting: notificationClickPerformer,
            focusedResolving: notificationNavSeams,
            // Route the focused-mark jump through `AppDelegate.jumpToLatestUnread`
            // so its `#if DEBUG` `jumpUnreadInvoked` recorder and nil-store guard
            // still fire exactly as before; map the resolved notification back to
            // its id for the package boundary.
            focusedJump: {
                [unowned self] excludedNotificationId, excludedWorkspaceId, excludedWindowDockTarget in
                self.jumpToLatestUnread(
                    excludingNotificationId: excludedNotificationId,
                    excludingWorkspaceId: excludedWorkspaceId,
                    excludingWindowDockTarget: excludedWindowDockTarget
                )?.id
            }
        )
    /// OS notification delivery/response coordination, extracted into
    /// `CmuxNotifications`. The app target injects the concrete
    /// `UNUserNotificationCenter`, terminal identifiers from
    /// `TerminalNotificationStore`, localized action titles, and the weak-owner
    /// Feed/app activation seam.
    lazy var notificationDeliverySeams = NotificationDeliverySeamAdapter(owner: self)
    lazy var notificationDelivery = NotificationDeliveryCoordinator(
        center: TerminalNotificationStore.shared.userNotificationCenter,
        terminalNavigation: notificationNavigation,
        terminalReplying: notificationDeliverySeams,
        feedReplying: notificationDeliverySeams,
        applicationActivation: notificationDeliverySeams,
        terminalIdentifiers: TerminalNotificationDeliveryIdentifiers(
            categoryIdentifier: TerminalNotificationStore.categoryIdentifier,
            textReplyCategoryIdentifier: TerminalNotificationStore.textReplyCategoryIdentifier,
            showActionIdentifier: TerminalNotificationStore.actionShowIdentifier,
            replyActionIdentifier: TerminalNotificationStore.actionReplyIdentifier,
            retargetsToLiveSurfaceOwnerUserInfoKey: TerminalNotificationStore.retargetsToLiveSurfaceOwnerUserInfoKey
        ),
        actionTitles: notificationDeliveryActionTitles
    )
    private var notificationDeliveryActionTitles: NotificationDeliveryActionTitles {
        NotificationDeliveryActionTitles(
            show: String(
                localized: "terminal.notification.action.show",
                defaultValue: "Show"
            ),
            reply: String(
                localized: "terminal.notification.action.reply",
                defaultValue: "Reply"
            ),
            replySend: String(
                localized: "terminal.notification.action.replySend",
                defaultValue: "Send"
            ),
            replyPlaceholder: String(
                localized: "terminal.notification.action.replyPlaceholder",
                defaultValue: "Message the agent…"
            ),
            feedPermissionAllowOnce: String(
                localized: "feed.notification.permission.allowOnce",
                defaultValue: "Allow Once"
            ),
            feedPermissionAlways: String(
                localized: "feed.notification.permission.always",
                defaultValue: "Always"
            ),
            feedPermissionAll: String(
                localized: "feed.notification.permission.all",
                defaultValue: "All tools"
            ),
            feedPermissionDeny: String(
                localized: "feed.notification.permission.deny",
                defaultValue: "Deny"
            ),
            feedExitPlanUltraplan: String(
                localized: "feed.notification.exitPlan.ultraplan",
                defaultValue: "Ultraplan"
            ),
            feedExitPlanManual: String(
                localized: "feed.notification.exitPlan.manual",
                defaultValue: "Manual"
            ),
            feedExitPlanAutoAccept: String(
                localized: "feed.notification.exitPlan.autoAccept",
                defaultValue: "Auto"
            ),
            feedExitPlanRevise: String(
                localized: "feed.notification.exitPlan.revise",
                defaultValue: "Revise…"
            ),
            feedQuestionReply: String(
                localized: "feed.notification.question.reply",
                defaultValue: "Reply"
            ),
            feedQuestionOther: String(
                localized: "feed.notification.question.other",
                defaultValue: "Other…"
            )
        )
    }
    // The open-routing trio (`openNotification` / `openNotificationInContext` /
    // `openNotificationFallback`) intentionally stays in `AppDelegate`, reached through the
    // open-routing seam (`openRouted` / `openInWindow` / `openInActiveWindowFallback`). Those three
    // methods weave ~15 branch-specific `#if DEBUG` jump-unread UI-test recorder payloads through
    // their control flow (per early-return and per success path); re-homing them as injected
    // closures could not preserve byte-identical payloads/ordering without risking a changed or
    // duplicated payload that the jump-unread XCUITest asserts on, so they are left app-side per
    // the wave brief's escape hatch. The coordinator's `onDidFocusForJumpUnread` hook is therefore
    // left unwired (wiring it would double-record). The recorder-FREE members of the open/click
    // cluster did move into the package this wave: the reveal-in-Finder side effect now lives in `NotificationClickPerformer` (behind `FinderRevealing`), and the entire focused-mark state
    // machine lives in `FocusedNotificationMarker` (behind `FocusedNotificationResolving`).
    /// The auth graph, injected once via `configure(...)` at app startup.
    private(set) var auth: MacAuthComposition?
    /// Explicit Cloud machine pins and stable fleet order, built by the composition root.
    private(set) var cloudMachinePinStore: CloudMachinePinStore?
    /// "Introducing cmux cloud", shown once from the first main window.
    private(set) lazy var cloudWelcomeWindowController = CloudWelcomeWindowController()
    private(set) lazy var cloudActivationCoordinator = CloudActivationCoordinator(prepare: { try await CmuxTuiSurfaceProviderRegistry.shared.prepareForActivation() }, cleanup: { await CmuxTuiSurfaceProviderRegistry.shared.cancelActivationPreparation() }, analytics: .app)
    var cloudWorkspaceCoordinator: CloudWorkspaceCoordinator?
    var cloudWorkspaceOperationController: CloudWorkspaceOperationController?
    var deviceWorkspaceCreationCoordinator: DeviceWorkspaceCreationCoordinator?
    var newMachineSheetPresenter: (any NewMachineSheetPresenting)?
    /// Strongly-held observers for every active TabManager. Each observer owns
    /// Combine subscriptions that publish workspace.updated to mobile clients.
    private var mobileWorkspaceListObservers: [ObjectIdentifier: MobileWorkspaceListObserver] = [:]
    private let agentChatTranscriptService = AgentChatTranscriptService()
    var settingsRuntime: SettingsRuntime?
    /// Injected before the coordinator is used; the managed-policy extension
    /// re-applies `DisableComputerUse` through it.
    var computerUseRuntimeService: ComputerUseRuntimeService?
    private(set) var browserDataImportCoordinator: BrowserDataImportCoordinator?
    weak var fileExplorerState: FileExplorerState?
    weak var fullscreenControlsViewModel: TitlebarControlsViewModel?
    weak var sidebarSelectionState: SidebarSelectionState?
    var shortcutLayoutCharacterProvider: (UInt16, NSEvent.ModifierFlags) -> String? = KeyboardLayout.character(forKeyCode:modifierFlags:)
    private var shortcutMatcher: ConfiguredShortcutMatcher {
        ConfiguredShortcutMatcher(layoutCharacterProvider: shortcutLayoutCharacterProvider)
    }
    private var workspaceObserver: NSObjectProtocol?
    private var lifecycleSnapshotObservers: [NSObjectProtocol] = []
    private var windowKeyObservers: [NSObjectProtocol] = []
    private var shortcutMonitor: Any?
    private var shortcutDefaultsObserver: NSObjectProtocol?
    private weak var agentInboxReplyFieldWindow: NSWindow?
    private var menuBarVisibilityObserver: NSObjectProtocol?
    private var mobileHostSettingsObserver: NSObjectProtocol?
    /// Applies MDM managed-policy transitions (browser/remote-control) while
    /// the app runs. Installed once from `installManagedPolicyEnforcement()`.
    var managedPolicyEnforcementObserver: ManagedPolicyEnforcementObserver?
    /// Suspends already-open Cloud attachments when the remote Cloud flag
    /// changes, while retaining their configurations for a later re-enable.
    var cloudFeatureFlagObserver: CloudFeatureAvailabilityObserver?
    /// Serializes `DisableCloud` transitions. A lift chains behind the
    /// teardown it follows, so an in-flight disable can never land after
    /// discovery has restarted (see `applyManagedCloudPolicy`).
    var managedCloudPolicyTask: Task<Void, Never>?
    private var reloadConfigurationMenuItemRefreshScheduled = false
    /// Orchestrates per-window cmux config-store reloads + window-title refresh.
    /// Holds `self` weakly through the environment seam to avoid a retain cycle.
    private lazy var configStoreReloadCoordinator: CmuxConfigStoreReloadCoordinator = {
        CmuxConfigStoreReloadCoordinator(environment: self) { source, storeCount in
#if DEBUG
            cmuxDebugLog("cmuxConfig.reload source=\(source) stores=\(storeCount)")
#endif
        }
    }()
    /// Reloads the Ghostty config when one of its files changes on disk.
    private lazy var ghosttyConfigLiveReloadCoordinator: GhosttyConfigLiveReloadCoordinator = {
        GhosttyConfigLiveReloadCoordinator(
            snapshotReader: DiscoveryGhosttyConfigLiveReloadSnapshotReader(
                currentBundleIdentifier: Bundle.main.bundleIdentifier,
                appSupportDirectory: FileManager.default.urls(
                    for: .applicationSupportDirectory,
                    in: .userDomainMask
                ).first,
                configHomeDirectory: DiscoveryGhosttyConfigLiveReloadSnapshotReader.configHomeDirectory(
                    environment: ProcessInfo.processInfo.environment
                )
            ),
            changeSource: FileWatcherGhosttyConfigChangeSource()
        ) { [weak self] in
            _ = self?.reloadConfiguration(source: "ghosttyConfigFileWatcher")
        }
    }()
    /// Shows Ghostty config errors after a load, once per distinct set.
    private lazy var ghosttyConfigDiagnosticsNoticePresenter = GhosttyConfigDiagnosticsNoticePresenter(
        isMainWindow: { [weak self] window in
            self?.isMainTerminalWindow(window) ?? false
        }
    )
    private var cmuxConfigDiagnosticMessages: [String: [String]] = [:]
    private var splitButtonTooltipRefreshScheduled = false
    private var didScheduleGhosttyCrashBreadcrumbCheck = false
    private var ghosttyCrashBreadcrumbTask: Task<Void, Never>?
    /// Shared result for the one crash-artifact scan used by both the
    /// diagnostic notification and the rare missing-primary recovery probe.
    private var pendingCrashScanTask: Task<GhosttyCrashBreadcrumb.PendingCrash?, Never>?
    private var isWaitingForStartupCrashRecoveryProbe = false
    private var deferredInitialMainWindowBootstrapDebugSource: String?
    struct PendingConfiguredShortcutChord {
        let firstStroke: ShortcutStroke
        let windowNumber: Int?
    }
    var pendingConfiguredShortcutChord: PendingConfiguredShortcutChord?
    var activeConfiguredShortcutChordPrefixForCurrentEvent: ShortcutStroke?
    var shortcutEventFocusContextCache: ShortcutEventFocusContextCache?
    var shortcutEventAlternateScreenCache: ShortcutEventAlternateScreenCache?
    private var ghosttyConfigObserver: NSObjectProtocol?
    private var globalFontMagnificationObserver: NSObjectProtocol?
    var ghosttyGotoSplitLeftShortcut: StoredShortcut?
    var ghosttyGotoSplitRightShortcut: StoredShortcut?
    var ghosttyGotoSplitUpShortcut: StoredShortcut?
    var ghosttyGotoSplitDownShortcut: StoredShortcut?
    var ghosttyGotoSplitPreviousShortcut: StoredShortcut?
    var ghosttyGotoSplitNextShortcut: StoredShortcut?
    private var browserAddressBarFocusedPanelId: UUID?
    /// Owns the browser omnibar selection-repeat state machine, extracted into
    /// `CmuxBrowser`. The app delegate is the composition root: it injects
    /// the `NotificationCenter` selection-move sink and the debug-trace sink.
    private lazy var browserOmnibarSelectionRepeat: BrowserOmnibarSelectionRepeatCoordinator = {
        let debugLog: BrowserOmnibarSelectionRepeatCoordinator.DebugLog?
#if DEBUG
        debugLog = { line in cmuxDebugLog(line) }
#else
        debugLog = nil
#endif
        return BrowserOmnibarSelectionRepeatCoordinator(
            selectionMove: { panelId, delta in
                NotificationCenter.default.post(
                    name: .browserMoveOmnibarSelection,
                    object: panelId,
                    userInfo: ["delta": delta]
                )
            },
            debugLog: debugLog
        )
    }()
    private var browserAddressBarFocusObserver: NSObjectProtocol?
    private var browserAddressBarBlurObserver: NSObjectProtocol?
    private var browserWebViewFirstResponderObserver: NSObjectProtocol?
    let updateLog = UpdateLogStore()
    let focusLog = FocusLogStore()
    /// Process-wide identity of the workspace currently being sidebar-dragged in
    /// any window. Owned here (the composition root) and injected into every
    /// window's `SidebarDragState` so cross-window drops resolve a single drag.
    // TODO(de-singletonize): move SidebarWorkspaceDragRegistry off AppDelegate.shared when AppDelegate is decomposed.
    let sidebarWorkspaceDragRegistry = SidebarWorkspaceDragRegistry()
    #if DEBUG
    /// Debug-only registry mapping each mounted sidebar's window id to its live
    /// `SidebarDragState`, read by the `debug.sidebar.simulate_drag` handler.
    // TODO(de-singletonize): move SidebarDragStateRegistry off AppDelegate.shared when AppDelegate is decomposed.
    let sidebarDragStateRegistry = SidebarDragStateRegistry()
    var debugFocusedTerminalKeyRepairObserverForTesting: ((NSWindow, NSEvent, NSResponder?) -> Void)?
    #endif
    private lazy var updateController = UpdateController(
        log: updateLog,
        // `DisableAutoUpdate` (MDM): the updater never starts and manual checks
        // are suppressed while forced; `managedAutoUpdateAllowsCheck()` explains.
        isDisabledByPolicy: { ManagedDevicePolicy().isEnforced(.disableAutoUpdate) }
    )
    private let titlebarControlsLayoutModel = TitlebarControlsLayoutModel()
    private(set) lazy var titlebarAccessoryController = UpdateTitlebarAccessoryController(
        updateLog: updateLog,
        settingsRuntime: settingsRuntime,
        layoutModel: titlebarControlsLayoutModel
    )
    private let windowDecorationsController = WindowDecorationsController()
    /// Internal so app-host tests can substitute a controller whose Global
    /// Search callback records the request.
    var menuBarExtraController: MenuBarExtraController?
    private var transientGlobalSearchMenuBarExtraController: MenuBarExtraController?
    private var lastMenuBarExtraShouldInstall: Bool?
    /// App-owned computer-use graph; all runtime dependencies are injected here.
    private(set) lazy var computerUseUXCoordinator: ComputerUseUXCoordinator = {
        guard let computerUseRuntimeService else {
            preconditionFailure("ComputerUseRuntimeService must be injected before coordinator use")
        }
        let catalog = settingsRuntime?.catalog ?? SettingCatalog()
        let configStore = settingsRuntime?.jsonStore
            ?? JSONConfigStore(fileURL: CmuxConfigLocation().userConfigFile)
        return ComputerUseUXCoordinator(
            liveAgentIndex: SharedLiveAgentIndex.shared,
            stateRepository: ComputerUseStateRepository(
                authenticationKey: computerUseRuntimeService.stateAuthenticationKey
            ),
            stateDirectoryURL: computerUseRuntimeService.stateDirectoryURL,
            configStore: configStore,
            enabledKey: catalog.computerUse.enabled,
            showInMenuBarKey: catalog.computerUse.showInMenuBar,
            liveSettingRepository: ComputerUseLiveSettingRepository(
                fileURL: TerminalSurface.computerUseLiveSettingFileURL(
                    homeDirectory: FileManager.default.homeDirectoryForCurrentUser
                )
            ),
            runtimeService: computerUseRuntimeService,
            userDefaults: .standard,
            workspaceTitle: { [weak self] in self?.tabTitle(for: $0) },
            featureEnabled: { CmuxFeatureFlags.shared.isComputerUseUXEnabled },
            ownsSurface: { [weak self] surfaceID, workspaceID in
                self?.ownsLocalComputerUseSurface(surfaceID, workspaceID: workspaceID) == true
            }
        )
    }()
    internal lazy var mainWindowVisibilityController = MainWindowVisibilityController(
        dependencies: .init(
            isActivationSuppressed: {
                TerminalController.shouldSuppressSocketCommandActivation()
                    && !TerminalController.socketCommandAllowsInAppFocusMutations()
            },
            setActiveMainWindow: { [weak self] window in
                self?.setActiveMainWindow(window)
            }
        )
    )
    private static let serviceErrorNoPath = NSString(string: String(localized: "error.clipboardFolderPath", defaultValue: "Could not load any folder path from the clipboard."))
    private static let didInstallWindowKeyEquivalentSwizzle: Void = {
        let targetClass: AnyClass = NSWindow.self
        let originalSelector = #selector(NSWindow.performKeyEquivalent(with:))
        let swizzledSelector = #selector(NSWindow.cmux_performKeyEquivalent(with:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallWindowFirstResponderSwizzle: Void = {
        let targetClass: AnyClass = NSWindow.self
        let originalSelector = #selector(NSWindow.makeFirstResponder(_:))
        let swizzledSelector = #selector(NSWindow.cmux_makeFirstResponder(_:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallWindowSendEventSwizzle: Void = {
        let targetClass: AnyClass = NSWindow.self
        let originalSelector = #selector(NSWindow.sendEvent(_:))
        let swizzledSelector = #selector(NSWindow.cmux_sendEvent(_:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallApplicationSendEventSwizzle: Void = {
        let targetClass: AnyClass = NSApplication.self
        let originalSelector = #selector(NSApplication.sendEvent(_:))
        let swizzledSelector = #selector(NSApplication.cmux_applicationSendEvent(_:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallApplicationSendActionSwizzle: Void = {
        let targetClass: AnyClass = NSApplication.self
        let originalSelector = #selector(NSApplication.sendAction(_:to:from:))
        let swizzledSelector = #selector(NSApplication.cmux_sendAction(_:to:from:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()
    private static let didInstallApplicationAccessibilitySwizzle: Void = {
        let targetClass: AnyClass = NSApplication.self
        let originalSelector = #selector(NSApplication.accessibilityAttributeValue(_:))
        let swizzledSelector = #selector(NSApplication.cmux_accessibilityAttributeValue(_:))
        guard let originalMethod = class_getInstanceMethod(targetClass, originalSelector),
              let swizzledMethod = class_getInstanceMethod(targetClass, swizzledSelector) else {
            return
        }
        method_exchangeImplementations(originalMethod, swizzledMethod)
    }()

    /// Live `cmux diff` viewer subprocesses, keyed by pid, retained until they exit.
    /// Declared outside `#if DEBUG` because process retention is production behavior.
    private var diffViewerProcesses: [Int32: Process] = [:]
    /// In-flight agent-aware diff launches, keyed so repeated shortcuts do not fan out large baseline parses.
    var openDiffViewerAgentContextTasks: [String: Task<Void, Never>] = [:]
    var openDiffViewerAgentContextPendingRequests: [String: OpenDiffViewerAgentContextRequest] = [:]

#if DEBUG
    private var didSetupJumpUnreadUITest = false
    private var jumpUnreadFocusExpectation: (tabId: UUID, surfaceId: UUID)?
    private var jumpUnreadFocusObserver: NSObjectProtocol?
    private var didSetupTerminalCmdClickUITest = false
    private var didSetupGotoSplitUITest = false
    private var didSetupBonsplitTabDragUITest = false
    private var didSetupTerminalViewportUITest = false
    private var terminalCmdClickUITestPoller: DispatchSourceTimer?
    private var bonsplitTabDragUITestRecorder: DispatchSourceTimer?
    private var terminalViewportUITestRecorder: TerminalViewportUITestRecorder?
    private var gotoSplitUITestRecorder: DispatchSourceTimer?
    private var gotoSplitUITestObservers: [NSObjectProtocol] = []
    private var didSetupMultiWindowNotificationsUITest = false
    private var didSetupDisplayResolutionUITestDiagnostics = false
    private var displayResolutionUITestObservers: [NSObjectProtocol] = []
    private lazy var feedSidebarUITestCoordinator = FeedSidebarUITestCoordinator(
        environment: ProcessInfo.processInfo.environment,
        notificationCenter: .default,
        windowContextOwner: self,
        reveal: { [weak self] in
            guard let self else { return nil }
            let result = self.debugRevealRightSidebarInActiveMainWindow(
                mode: .dock,
                focusFirstItem: false,
                preferredWindow: NSApp.keyWindow ?? NSApp.mainWindow
            )
            return .init(
                revealed: result.revealed,
                visible: result.visible,
                contextFound: result.contextFound,
                stateFound: result.stateFound,
                activeMode: result.activeMode
            )
        },
        isPending: { requestId in
            FeedCoordinator.shared.store?.items.contains { item in
                guard item.status.isPending else { return false }
                if case .permissionRequest(let itemRequestId, _, _, _) = item.payload {
                    return itemRequestId == requestId
                }
                return false
            } ?? false
        },
        pushClient: FeedSidebarUITestPushClient(handleSocketLine: {
            TerminalController.shared.handleSocketLine($0)
        }),
        recordDiagnostics: { [weak self] stage in
            self?.uiTestDiagnosticsWriter.write(stage: stage)
        }
    )
    private var didSetupPortalStatsUITestDiagnostics = false
    private var portalStatsUITestObservers: [NSObjectProtocol] = []
    private lazy var uiTestSocketSanityCoordinator = UITestSocketSanityCoordinator(
        dependencies: .init(
            configuration: { [weak self] in self?.socketListenerConfigurationIfEnabled() },
            activeSocketPath: { path in
                TerminalController.shared.activeSocketPath(preferredPath: path)
            },
            health: { path in
                TerminalController.shared.socketListenerHealth(expectedSocketPath: path)
            },
            probe: { [weak self] command, path, timeout in
                self?.socketTransport.probeCommand(command, at: path, timeout: timeout)
            },
            restart: { [weak self] source in
                self?.restartSocketListenerIfEnabled(source: source)
            },
            recordStage: { [weak self] stage in
                self?.recordUITestSocketSanityStage(stage)
            }
        )
    )
    private lazy var uiTestDiagnosticsWriter = UITestDiagnosticsWriter(
        isRunningUnderXCTest: { [weak self] environment in
            self?.isRunningUnderXCTest(environment) ?? false
        },
        socketDiagnostics: { [weak self] environment in
            self?.uiTestSocketSanityDiagnostics(environment: environment) ?? [:]
        },
        renderDiagnostics: { [weak self] in
            self?.currentUITestRenderDiagnosticsForWriter()
        }
    )

    private func uiTestSocketSanityDiagnostics(environment: [String: String]) -> [String: String] {
        uiTestSocketSanityCoordinator.diagnostics(environment: environment)
    }

    private func recordUITestSocketSanityStage(_ stage: String) {
        uiTestDiagnosticsWriter.write(stage: stage)
    }
    var debugCloseMainWindowConfirmationHandler: ((NSWindow) -> Bool)?
    /// Test seam: with `debugCloseMainWindowConfirmationHandler`, reports the
    /// "Don't ask again" warnings offered and returns whether it was ticked.
    var debugCloseMainWindowDontAskAgainHandler: ((CloseWarningKinds) -> Bool)?
    /// Test seam: when set, ``openDiffViewerForFocusedWorkspace(for:)`` invokes this
    /// instead of spawning the bundled `cmux diff` CLI, so shortcut-dispatch tests can
    /// assert routing without launching a subprocess.
    var debugOpenDiffViewerHandler: (() -> Void)?
    // Keep debug-only windows alive when tests intentionally inject key mismatches.
    private var debugDetachedContextWindows: [NSWindow] = []

    private func childExitKeyboardProbePath() -> String? {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_CHILD_EXIT_KEYBOARD_SETUP"] == "1",
              let path = env["CMUX_UI_TEST_CHILD_EXIT_KEYBOARD_PATH"],
              !path.isEmpty else {
            return nil
        }
        return path
    }

    private func childExitKeyboardProbeHex(_ value: String?) -> String {
        guard let value else { return "" }
        return value.unicodeScalars
            .map { String(format: "%04X", $0.value) }
            .joined(separator: ",")
    }

    private func writeChildExitKeyboardProbe(_ updates: [String: String], increments: [String: Int] = [:]) {
        guard let path = childExitKeyboardProbePath() else { return }
        var payload: [String: String] = {
            guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
                return [:]
            }
            return object
        }()
        for (key, by) in increments {
            let current = Int(payload[key] ?? "") ?? 0
            payload[key] = String(current + by)
        }
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
#endif
    var mainWindowContexts: [ObjectIdentifier: MainWindowContext] {
        get { mainWindowLifecycleCoordinator.registeredContextsByLookupKey }
        set { mainWindowLifecycleCoordinator.replaceRegisteredContextLookups(newValue) }
    }
    var saveWorkspaceActionTasks: [UUID: Task<Void, Never>] = [:]
    /// The app-managed Cloud tunnel (see `AppDelegate+CloudTunnel.swift`).
    var cloudTunnelCoordinator: CloudTunnelCoordinator?
    var cloudOperations: CloudOperationRecorder?
    var cloudDiagnosticsWindowController: NSWindowController?
    /// The in-flight sign-out teardown of that tunnel, so a second sign-out
    /// replaces rather than stacks it.
    var cloudTunnelTeardownTask: Task<Void, Never>?
    /// Brings the tunnel down when Cloud Machines is turned off at runtime.
    var cloudTunnelActivationObserver: CloudTunnelActivationObserver?
    private var mainWindowControllers: [MainWindowController] = []

    /// Tracks the cascade point for new windows, matching Ghostty's upstream algorithm.
    /// Reset to `.zero` so the first window seeds the point from its own position.
    private var lastCascadePoint = NSPoint.zero
    private(set) var startupSessionSnapshot: AppSessionSnapshot?
    private var didPrepareStartupSessionSnapshot = false
    /// Classification of the process that preceded this launch. Captured before
    /// the current run arms its sentinel so a crash can recover a missing primary
    /// snapshot from the immutable `-previous` copy.
    private var previousSessionLaunchWasUnclean = false
    /// Read-only view for agent session recovery (`AgentSessionRecovery.swift`).
    var previousLaunchWasUncleanForRecovery: Bool { previousSessionLaunchWasUnclean }
    /// When the previous (possibly crashed) run launched; recovery only
    /// considers agent sessions active since then.
    var previousSessionLaunchStartedAt: Date?
    var didScheduleAgentSessionRecovery = false
    private var didCaptureSessionLaunchState = false
    private var didArmSessionLaunchSentinel = false
    var didAttemptStartupSessionRestore = false
    var isApplyingSessionRestore = false
    /// True only when it is safe to enumerate the window/tab tree for the v2
    /// control pre-mint pass (#2751): the initial session-restore decision has
    /// resolved (`didAttemptStartupSessionRestore`) AND no restore pass is
    /// currently populating a tab manager in place (`!isApplyingSessionRestore`).
    /// Deliberately FALSE during the pre-attempt window, the deferred
    /// signing-secret window (where `didAttemptStartupSessionRestore` stays
    /// false until the secret arrives), and while `restoreSessionSnapshot` runs
    /// — the exact windows in which iterating a half-built tree faults. Refs
    /// mint lazily meanwhile, so skipping the pre-mint is safe.
    var didCompleteInitialSessionRestore: Bool {
        didAttemptStartupSessionRestore && !isApplyingSessionRestore
    }
    /// Durable navigation links that arrived before startup restore registered
    /// their target workspaces.
    var pendingStartupNavigationURLRequests: [CmuxNavigationURLRequest] = []
    private let sessionPersistenceQueue = DispatchQueue(
        label: "com.cmuxterm.app.sessionPersistence",
        qos: .utility
    )
    /// Crash-safe scrollback checkpoints; see `SessionScrollbackCheckpoint.swift`.
    var sessionScrollbackCheckpointCoordinator: SessionScrollbackCheckpointCoordinator?
    let sessionScrollbackCheckpointQueue = DispatchQueue(
        label: "com.cmuxterm.app.sessionScrollbackCheckpoint",
        qos: .utility
    )
    /// Holds back primary snapshot writes from a launch that restored less
    /// than it started from; installed by startup snapshot preparation or the
    /// first save, whichever comes first.
    var sessionSnapshotOverwriteGuard: SessionSnapshotOverwriteGuard?
    /// Session snapshot persistence (CmuxSession); composition-root owned.
    /// `nonisolated` because the autosave write block runs on `sessionPersistenceQueue`.
    nonisolated let sessionSnapshotStore: any SessionSnapshotStoring<AppSessionSnapshot> = SessionSnapshotRepository(
        schemaVersion: SessionSnapshotSchema.currentVersion,
        bundleIdentifier: Bundle.main.bundleIdentifier,
        decoderUserInfo: [.cmuxTrustedPersistedSessionSnapshot: true]
    )
    private lazy var sessionSnapshotPersistenceWriter = SessionSnapshotPersistenceWriter(
        store: sessionSnapshotStore,
        queue: sessionPersistenceQueue
    )
    private lazy var sessionAutosaveCoordinator = SessionAutosaveCoordinator(
        isTerminatingApp: { [weak self] in self?.isTerminatingApp ?? true },
        isStartupSessionRestorePending: { [weak self] in
            guard let self else { return true }
            return !self.didAttemptStartupSessionRestore
        },
        currentTTYDeviceBindings: { [weak self] in
            self?.currentSurfaceTTYDeviceBindings() ?? [:]
        },
        fingerprint: { [weak self] restorableAgentIndex, surfaceResumeBindingIndex in
            self?.sessionAutosaveFingerprint(
                includeScrollback: false,
                restorableAgentIndex: restorableAgentIndex,
                surfaceResumeBindingIndex: surfaceResumeBindingIndex
            )
        },
        save: { [weak self] restorableAgentIndex, surfaceResumeBindingIndex in
            guard let self else { return false }
            return self.saveSessionSnapshot(
                includeScrollback: false,
                restorableAgentIndex: restorableAgentIndex,
                surfaceResumeBindingIndex: surfaceResumeBindingIndex
            )
        },
        saveCurrentSnapshot: { [weak self] in
            guard let self else { return false }
            return self.saveSessionSnapshotUsingCachedProcessDetectedIndexes(includeScrollback: false)
        },
        onTimerTick: { [weak self] in
            self?.sessionScrollbackCheckpointCoordinator?.tickIfDue()
        }
    )
    /// Accessibility window-hierarchy cache (CmuxWindowing); composition-root
    /// owned. The `NSApplication` AX swizzle forwards to it behind
    /// ``AccessibilityWindowCaching``.
    /// `nonisolated(unsafe)`: the existential is non-Sendable, but it is only
    /// touched from the main-actor AX swizzle path (callers hold it on main),
    /// matching the other non-Sendable composition-root members (`shared`).
    nonisolated(unsafe) let accessibilityWindowCache: any AccessibilityWindowCaching = AccessibilityWindowCache()
    /// First-responder bypass guard (CmuxBrowserPanel); composition-root owned.
    /// The `NSWindow.makeFirstResponder` swizzle reads `isActive` and
    /// `BrowserPanel` wraps responder-churning devtools work in `withBypass(_:)`.
    nonisolated let browserFirstResponderBypass = BrowserFirstResponderBypass()
    private nonisolated static let launchServicesRegistrationQueue = DispatchQueue(
        label: "com.cmuxterm.app.launchServicesRegistration",
        qos: .utility
    )
    private nonisolated static func enqueueLaunchServicesRegistrationWork(_ work: @escaping @Sendable () -> Void) {
        launchServicesRegistrationQueue.async(execute: work)
    }
    private var lastPersistedSessionWindowIds: [UUID] = []
    var lastTypingActivityAt: TimeInterval { sessionAutosaveCoordinator.lastTypingActivityAt }
    var didHandleExplicitOpenIntentAtStartup = false
    private var didScheduleInitialMainWindowBootstrap = false
    var shouldDeferInitialMainWindowBootstrapForExternalConfirmation = false
    private var didBootstrapInitialMainWindow = false
    var isTerminatingApp = false
    private var closedWindowHistorySuppressedWindowIds: Set<UUID> = []
#if DEBUG
    var closeMainWindowContainingTabIdObserverForTesting: ((UUID, Bool) -> Void)?
    /// Test seam: reports each main-window should-close request and whether the
    /// user already confirmed that close through a cmux dialog.
    var mainWindowShouldCloseObserverForTesting: ((NSWindow, Bool) -> Void)?
#endif
    /// Main windows whose close the user already accepted in a cmux dialog
    /// ("Close window?", "Close workspace?", ...). While a window is in this set,
    /// the should-close path treats the close as confirmed, so closing the last
    /// window does not stack a second "Quit cmux?" dialog on the first.
    private var preconfirmedMainWindowCloses: Set<ObjectIdentifier> = []
    // Avoid showing the quit warning twice after confirmation.
    private var isQuitWarningConfirmed = false
    /// Set when Sparkle is about to relaunch to finish an update, so the terminate it
    /// requests next skips the quit confirmation the user already gave by installing.
    private var isRelaunchingForUpdate = false
    // One-shot guard for deferred terminate replies.
    private var didReplyToTerminate = false
    // True while owned asynchronous cleanup controls the terminate reply.
    private var isAwaitingTerminateCleanup = false
    private var terminateCleanupPhase: TerminateCleanupPhase?
    private var terminateOwnedCleanupTask: Task<Void, Never>?
    private var terminateCleanupWatchdogTask: Task<Void, Never>?
    /// Force-exits if AppKit's terminate gauntlet wedges (#6758).
    private let terminationWatchdog = TerminationWatchdog()
    private var activeQuitConfirmationAlertPresenter: QuitConfirmationAlertPresenter?
    private var activeQuitConfirmationOwnsTerminateRequest = false
    private var didInstallLifecycleSnapshotObservers = false
    static let screenChangeReconcileNotification = Notification.Name("com.cmuxterm.app.screenChangeReconcile")
    static let displayReconfigurationNotification = Notification.Name("com.cmuxterm.app.displayReconfiguration")
    static let screenChangeReconcileRetryLimit = 3
    var windowConfigFrames: [UUID: SessionConfigFrameRing] = [:]
    var lastAppliedConfigurationSignature: String?
    var lastVisibleFrameFitTopologySignature: [MainWindowVisibleFrameTopologySignatureEntry]?
    var didObserveUnknownVisibleFrameFitTopology = false
    var didObserveUnknownDisplayConfiguration = false
    /// Set by a CoreGraphics display reconfiguration, cleared once a reconcile
    /// has a trusted signature. Lets reconcile tell a display flap that settled
    /// on the same configuration apart from a Dock resize.
    var didObserveDisplayReconfigurationSinceReconcile = false
    var visibleFrameFitTopologyRetryBudget = 0
    var screenChangeReconcileRetryBudget = 0
    var isScreenChangeCaptureSuppressed = false
    var screenChangeCaptureSuppressionSignature: String?
    var screenChangeCaptureSuppressionSignatureGeneration: Int?
    var displayReconfigurationGeneration = 0
    var didRegisterDisplayReconfigurationCallback = false
    private var didDisableSuddenTermination = false
    /// Owns the per-window command-palette state.
    let commandPaletteWindowStore = CommandPaletteWindowStore()
    private let mainThreadHangWatchdog: MainThreadHangWatchdog

    var updateViewModel: UpdateStateModel {
        updateController.model
    }

#if DEBUG
    private func pointerString(_ object: AnyObject?) -> String {
        guard let object else { return "nil" }
        return String(describing: Unmanaged.passUnretained(object).toOpaque())
    }

    private func summarizeContextForWorkspaceRouting(_ context: MainWindowContext?) -> String {
        guard let context else { return "nil" }
        let window = context.window ?? windowForMainWindowId(context.windowId)
        let windowNumber = window?.windowNumber ?? -1
        let key = window?.isKeyWindow == true ? 1 : 0
        let main = window?.isMainWindow == true ? 1 : 0
        let visible = window?.isVisible == true ? 1 : 0
        let selected = context.tabManager.selectedTabId.map { String($0.uuidString.prefix(8)) } ?? "nil"
        return "wid=\(context.windowId.uuidString.prefix(8)) win=\(windowNumber) key=\(key) main=\(main) vis=\(visible) tabs=\(context.tabManager.tabs.count) sel=\(selected) tm=\(pointerString(context.tabManager))"
    }

    private func summarizeAllContextsForWorkspaceRouting() -> String {
        guard !mainWindowContexts.isEmpty else { return "<none>" }
        return mainWindowContexts.values
            .map { summarizeContextForWorkspaceRouting($0) }
            .joined(separator: " | ")
    }

    private func logWorkspaceCreationRouting(
        phase: String,
        source: String,
        reason: String,
        event: NSEvent?,
        chosenContext: MainWindowContext?,
        workspaceId: UUID? = nil,
        workingDirectory: String? = nil
    ) {
        let eventWindowNumber = event?.window?.windowNumber ?? -1
        let eventNumber = event?.windowNumber ?? -1
        let eventChars = safeShortcutCharactersIgnoringModifiers(for: event)
        let eventKeyCode = event.map { String($0.keyCode) } ?? "nil"
        let keyWindowNumber = NSApp.keyWindow?.windowNumber ?? -1
        let mainWindowNumber = NSApp.mainWindow?.windowNumber ?? -1
        let ws = workspaceId.map { String($0.uuidString.prefix(8)) } ?? "nil"
        let wd = workingDirectory.map { String($0.prefix(120)) } ?? "-"
        focusLog.append(
            "cmdn.route phase=\(phase) src=\(source) reason=\(reason) eventWin=\(eventWindowNumber) eventNum=\(eventNumber) keyCode=\(eventKeyCode) chars=\(eventChars) keyWin=\(keyWindowNumber) mainWin=\(mainWindowNumber) activeTM=\(pointerString(tabManager)) chosen={\(summarizeContextForWorkspaceRouting(chosenContext))} ws=\(ws) wd=\(wd) contexts=[\(summarizeAllContextsForWorkspaceRouting())]"
        )
    }

    private func safeShortcutCharactersIgnoringModifiers(for event: NSEvent?) -> String {
        guard let event, event.type == .keyDown || event.type == .keyUp else { return "" }
        return event.charactersIgnoringModifiers ?? ""
    }
#endif

    override init() {
        cloudBannerDismissalStore = CloudBannerDismissalStore(defaults: .standard)
        sshClipboardWriteTrustStore = SSHClipboardWriteTrustStore(defaults: .standard)
        let fileManager = FileManager.default
        if let bundleIdentifier = Bundle.main.bundleIdentifier,
           !bundleIdentifier.isEmpty,
           let applicationSupportDirectory = fileManager.urls(
               for: .applicationSupportDirectory,
               in: .userDomainMask
           ).first,
           let runnerExecutableURL = Bundle.main.resourceURL?
               .appendingPathComponent("bin/cmux", isDirectory: false),
           fileManager.isExecutableFile(atPath: runnerExecutableURL.path) {
            let broker = SudoBroker(
                paths: SudoBrokerPaths(
                    applicationSupportDirectory: applicationSupportDirectory,
                    bundleIdentifier: bundleIdentifier
                ),
                runnerExecutableURL: runnerExecutableURL,
                messages: .localized
            )
            sudoApprovalCoordinator = SudoApprovalCoordinator(
                broker: broker,
                presenter: SudoApprovalWindowPresenter()
            )
        } else {
            sudoApprovalCoordinator = nil
        }
        let hangDirectory = fileManager.urls(
            for: .libraryDirectory,
            in: .userDomainMask
        ).first?
            .appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent("cmux", isDirectory: true)
            .appendingPathComponent("hangs", isDirectory: true)
        let captureStore = hangDirectory.map {
            MainThreadHangCaptureStore(
                directory: $0,
                maximumCaptureCount: 8,
                fileManager: fileManager
            )
        }
        let sampleRunner = MainThreadHangSampleRunner(
            executableURL: URL(fileURLWithPath: "/usr/bin/sample")
        )
        let processIdentifier = ProcessInfo.processInfo.processIdentifier
        let appVersion = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString"
        ) as? String ?? "unknown"
        let appBuild = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion"
        ) as? String ?? "unknown"
        mainThreadHangWatchdog = MainThreadHangWatchdog(
            uptime: { ProcessInfo.processInfo.systemUptime },
            date: { .now },
            capture: { capturedAt, stallDuration in
                guard let captureStore,
                      let paths = captureStore.prepareCapture(
                          capturedAt: capturedAt,
                          processIdentifier: processIdentifier,
                          stallDuration: stallDuration,
                          appVersion: appVersion,
                          appBuild: appBuild
                      ) else {
                    return
                }
                sampleRunner.startSample(
                    processIdentifier: processIdentifier,
                    sampleURL: paths.sampleURL,
                    onCompletion: {
                        captureStore.secureCompletedSample(at: paths.sampleURL)
                    },
                    onFailure: { error in
                        captureStore.appendSampleLaunchError(error, to: paths.metadataURL)
                    }
                )
            }
        )
        super.init()
        // Capture the prior process before composition-root wiring begins. The
        // later configure/didFinish hooks remain idempotent fallbacks for
        // delegate lifecycles that bypass the normal SwiftUI path.
        captureSessionLaunchStateIfNeeded()
        Self.shared = self
        mainThreadHangWatchdog.start()
        AgentChatThemeSync.start()
        // Inverts the surface registry's legacy AppDelegate.shared reach-up:
        // the registry asks this delegate (via MainWindowRouteRetiring) to
        // audit recoverable route lifecycle after a surface unregisters.
        GhosttyApp.terminalSurfaceRegistry.attachRouteRetirer(self)
    }
    /// Shared native auth callback entrypoint for LaunchServices and embedded
    /// browser handoffs. `delivery` must be `.trustedEmbeddedBrowser` only for
    /// the embedded browser's policy-checked handoff; LaunchServices callbacks
    /// are `.external`, so unsolicited stateless ones need user approval.
    /// The returned value reflects completed sign-in.
    @MainActor
    func handleAuthCallbackURLInProcess(
        _ url: URL,
        delivery: AuthCallbackDelivery = .external
    ) async -> Bool {
        let callbackRouter = auth?.callbackRouter ?? AuthCallbackRouter()
        guard callbackRouter.isAuthCallbackURL(url) else {
            AuthDebugLog().log("auth.callback rejected: URL is not an accepted callback")
            return false
        }
        guard let accountFlow = auth?.accountFlow else {
            AuthDebugLog().log("auth.callback dropped: auth graph not configured yet")
            return false
        }
        let signedIn = await accountFlow.handleCallbackURL(url, delivery: delivery)
        guard signedIn else {
            AuthDebugLog().log("auth.callback did not complete sign-in")
            return false
        }
        await NativePricingPlanRefresh.refreshForProWelcomeChecklist()
        return true
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        #if DEBUG
        AuthDebugLog().log("auth.openURLs.received count=\(urls.count) summaries=\(urls.map(Self.authURLDebugSummary).joined(separator: "|"))")
        #endif
        if handleCmuxExternalURLs(from: urls) {
            #if DEBUG
            AuthDebugLog().log("auth.openURLs.handledByExternalRoutes count=\(urls.count)")
            #endif
            return
        }

        // Before the auth graph is configured, fall back to a default router
        // (built-in cmux schemes) so dropped callbacks are still detected.
        let callbackRouter = auth?.callbackRouter ?? AuthCallbackRouter()
        let authCallbacks = urls.filter(callbackRouter.isAuthCallbackURL)
        #if DEBUG
        AuthDebugLog().log("auth.openURLs.authCallbacks count=\(authCallbacks.count)")
        #endif
        for url in authCallbacks {
            Task { @MainActor in
                _ = await handleAuthCallbackURLInProcess(url, delivery: .external)
            }
        }
        let externalFileURLs = externalOpenFileURLs(from: urls)
        let terminalFileRequests = TerminalDefaultFileOpenRequest.requests(from: externalFileURLs)
        let terminalFilePaths = Set(terminalFileRequests.map { $0.fileURL.path(percentEncoded: false) })
        let fileURLs = externalFileURLs.filter { url in
            !terminalFilePaths.contains(url.standardizedFileURL.path(percentEncoded: false))
        }
        let directories = externalOpenDirectories(from: urls.filter { externalOpenURLIsDirectory($0) })
        guard !terminalFileRequests.isEmpty || !fileURLs.isEmpty || !directories.isEmpty else { return }

        prepareForExplicitOpenIntentAtStartup()
        for request in terminalFileRequests {
            openTerminalDefaultFileRequest(
                request,
                debugSource: "application.openURLs.defaultTerminal"
            )
        }
        for fileURL in fileURLs {
            _ = openFilePreviewInPreferredMainWindow(
                filePath: fileURL.path(percentEncoded: false),
                debugSource: "application.openURLs"
            )
        }
        for directory in directories {
            openWorkspaceForExternalDirectory(
                workingDirectory: directory,
                debugSource: "application.openURLs"
            )
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if hasVisibleMainTerminalWindow() {
            _ = synchronizeActiveMainWindowContext(preferredWindow: NSApp.keyWindow ?? NSApp.mainWindow)
            return true
        }
        if mainWindowVisibilityController.showApplicationWindows(
            windows: mainWindowsForVisibilityController(),
            reason: .applicationReopen,
            activation: .none
        ) == nil {
            _ = ensureInitialMainWindowIfNeeded()
        }
        return true
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Start the one browser-availability watcher before any gated view or
        // menu mounts: it is lazy, and its consumers only observe its
        // notification, so nothing else would bring it up (#10866).
        BrowserAvailabilityMonitor.shared.activate()
        startChiefIfEnabled()
        // Composition root for surfaces: this Mac's panes and every cloud machine's
        // cmux-tui session feed one catalog, and the sidebar, drag/drop, socket and CLI all
        // open through `SurfaceCatalog.project`.
        // Inject the live workspace registry into the catalog-owned rename service before
        // any restore or provider callbacks can reconcile a cloud binding.
        let cloudRenameEnvironment = CloudWorkspaceRenameEnvironment(
            workspace: { [weak self] workspaceID in
                self?.workspaceFor(tabId: workspaceID)
            },
            tabManager: { [weak self] workspaceID in
                self?.tabManagerFor(tabId: workspaceID)
            },
            workspaces: { [weak self] in
                self?.surfaceCatalogWorkspaces() ?? []
            }
        )
        SurfaceCatalog.shared.installCloudWorkspaceRenameService(
            CloudWorkspaceRenameService(environment: cloudRenameEnvironment)
        )
        TerminalPredictionCenter.shared.bindEnabledSetting(
            userDefaultsKey: SettingCatalog().terminal.predictiveLocalEcho.userDefaultsKey,
            defaultValue: SettingCatalog().terminal.predictiveLocalEcho.defaultValue
        )
        SurfaceCatalog.shared.register(LocalSurfaceProvider.shared)
        SurfaceCatalog.shared.focusProjection = { projection in
            SurfacePaneFactory.focus(panelID: projection.panelID, in: projection.workspaceID)
        }
        CmuxTuiSurfaceProviderRegistry.shared.start(catalog: .shared)
        let env = ProcessInfo.processInfo.environment
        let telemetryEnabled = TelemetrySettings.enabledForCurrentLaunch
        let sentryStartupPolicy = MacSentryStartupPolicy(
            environment: env,
            telemetryEnabled: telemetryEnabled
        )
        let isRunningUnderXCTest = sentryStartupPolicy.isRunningUnderXCTest
        if !isRunningUnderXCTest {
            PostHogAnalytics.shared.recordLaunchIdentity()
        }
        StartupBreadcrumbLog.append(
            "appDelegate.didFinish.begin",
            fields: [
                "xctest": isRunningUnderXCTest ? "1" : "0",
                "telemetry": telemetryEnabled ? "1" : "0"
            ]
        )
        AppIconLaunchState.markDidFinishLaunching()
        AppearanceSettingsUserDefaultsObserver.shared.startObserving()
        systemAppearanceObserver.startObserving()
        accentColorObserver.startObserving()
        BrowserSystemProxyWatcher.shared.startObserving()
        if isRunningUnderXCTest {
            NSApp.setActivationPolicy(.regular)
        } else {
            MenuBarOnlySettings.normalizeLegacyStoredPreference()
            syncActivationPolicy()
        }
        StartupBreadcrumbLog.append("appDelegate.didFinish.activationPolicy.synced")
        if !isRunningUnderXCTest {
            startSudoApprovalCoordinator()
        }
        // Prewarm the restorable-agent index (see closedPanelHistoryEntry) and the agent
        // message journal off the main thread, so the first close or command palette open
        // after launch doesn't load either synchronously on main.
        if !isRunningUnderXCTest {
            SharedLiveAgentIndex.shared.scheduleRefreshIfStale()
            AgentMessageCenter.warmStoreOffMain()
        }

        claimAuthCallbackURLSchemes()
        StartupBreadcrumbLog.append("appDelegate.didFinish.authSchemes.claimed")

        // Install the Feed (workstream) store. Separate from the transport
        // wiring: the store is a plain singleton here, and the socket
        // `feed.*` V2 verbs in `TerminalController` push into it directly
        // via `FeedCoordinator`.
        FeedCoordinator.shared.install(
            store: WorkstreamStore(
                transport: NullWorkstreamTransport(),
                persistence: WorkstreamPersistence(fileURL: WorkstreamPersistence.defaultFileURL()),
                workstreamIDNormalizer: { rawValue, source in
                    FeedWorkstreamIdentifier.canonicalizedRawValue(
                        agentID: source,
                        rawValue: rawValue
                    )
                },
                titleProvider: Self.feedWorkstreamTitle(for:)
            )
        )
        StartupBreadcrumbLog.append("appDelegate.didFinish.feedStore.installed")
        Task { @MainActor in
            await FeedCoordinator.shared.store?.start()
#if DEBUG
            feedSidebarUITestCoordinator.startIfNeeded()
#endif
        }

        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(handleThemesReloadNotification(_:)),
            name: CmuxThemeNotifications.reloadConfig,
            object: nil,
            suspensionBehavior: .deliverImmediately
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleReactGrabDidCopySelection(_:)),
            name: .reactGrabDidCopySelection,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleFeedRequestFocus(_:)),
            name: .feedRequestFocus,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleFeedRequestSendText(_:)),
            name: .feedRequestSendText,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAgentInboxReplyFieldFocusChanged(_:)),
            name: .agentInboxReplyFieldFocusChanged,
            object: nil
        )

#if DEBUG
        // UI tests run on a shared VM user profile, so persisted shortcuts can drift and make
        // key-equivalent routing flaky. Force defaults for deterministic tests. App-host test
        // processes already start from their own empty domain (TestProcessDefaults).
        if isRunningUnderXCTest {
            SystemWideHotkeySettings.reset()
            KeyboardShortcutSettings.resetAll()
            if TestProcessDefaults.isolatedDomainName == nil {
                Self.removeLegacyPersistedWindowGeometry()
                UserDefaults.standard.removeObjectIfPresent(
                    forKey: Self.persistedWindowGeometryDefaultsKey
                )
            }
        }
#endif

#if DEBUG
        uiTestDiagnosticsWriter.write(stage: "didFinishLaunching")
        CmuxMainRunLoopStallMonitor.shared.installIfNeeded()
        CmuxMainThreadTurnProfiler.shared.installIfNeeded()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.uiTestDiagnosticsWriter.write(stage: "after1s")
        }
#endif

        if sentryStartupPolicy.shouldStart {
            // Pre-warm locale before Sentry to avoid a startup data race.
            // Locale initialization (os.locale.ensureLocale / NSLocale._preferredLanguages)
            // on the main thread can race with Sentry's background init thread
            // calling posix.getenv, causing a SIGSEGV ~134ms after launch.
            // Forcing locale access here before SentrySDK.start eliminates the race.
            // Related to: #836
            _ = Locale.current
            _ = NSLocale.preferredLanguages

            StartupBreadcrumbLog.append("appDelegate.didFinish.sentry.begin")
            SentrySDK.start { options in
                options.dsn = "https://ecba1ec90ecaee02a102fba931b6d2b3@o4507547940749312.ingest.us.sentry.io/4510796264636416"
                #if DEBUG
                options.environment = "development"
                options.debug = true
                #else
                options.environment = "production"
                options.debug = false
                #endif
                options.sendDefaultPii = false

                // Performance tracing is disabled. The auto-instrumented root
                // `SentryTransaction.trace` serializes its `data` / `tags` /
                // `description` into the payload *after* `beforeSend` runs, and
                // the root tracer is not reachable through the public Sentry API,
                // so those fields cannot be scrubbed. Disabling transactions
                // removes that un-scrubbable egress path while keeping crash,
                // error, and app-hang reporting (which are independent of the
                // trace sample rate). cmux does not consume these performance
                // traces today.
                options.tracesSampleRate = 0.0
                // Keep app-hang tracking enabled, but avoid reporting short main-thread stalls
                // as hangs in normal user interaction flows.
                options.appHangTimeoutInterval = 8.0
                // Attach stack traces to all events
                options.attachStacktrace = true
                // Avoid recursively capturing failed requests from Sentry's own ingestion endpoint.
                options.enableCaptureFailedRequests = false
                // Report Objective-C exceptions that reach NSApplication's
                // reportException: hook with their reason and throw stack. The
                // matching executor-corruption path reaches this hook before
                // AppKit terminates the process. Some macOS 26+ drawing paths
                // call the class-level _crashOnException: method directly and
                // remain outside Sentry Cocoa 9.3.0's hook; a future SDK upgrade
                // can cover those paths too.
                options.enableUncaughtNSExceptionReporting = true
                // Structured logs power the transport diagnostics bridge
                // (TransportSentryReporter on the host diagnostic ring below).
                options.enableLogs = true
                // Redact file paths, emails, and secrets from every outgoing
                // event, breadcrumb, structured log, and (belt-and-suspenders,
                // if tracing is ever re-enabled) child performance span before
                // it leaves the device.
                let scrubber = SentryEventScrubber()
                options.beforeSend = { event in scrubber.scrub(event) }
                options.beforeBreadcrumb = { breadcrumb in scrubber.scrub(breadcrumb) }
                options.beforeSendSpan = { span in scrubber.scrub(span) }
                options.beforeSendLog = { log in scrubber.scrub(log) }
            }
            // Bridge the Mac host's transport diagnostic ring into Sentry:
            // every retained event becomes a breadcrumb + budget-limited log
            // line, and gated failures become events carrying the ring export.
            // The tap delivers on the ring's drain task, off the main thread.
            let transportReporter = TransportSentryReporter(
                role: .macHost,
                exportRing: { await MobileHostDiagnostics.log.export() }
            )
            transportSentryReporter = transportReporter
            MobileHostDiagnostics.log.setEventTap { event in
                transportReporter.ingest(event)
            }
            StartupBreadcrumbLog.append("appDelegate.didFinish.sentry.complete")
        }

        if telemetryEnabled && !isRunningUnderXCTest {
            StartupBreadcrumbLog.append("appDelegate.didFinish.posthog.begin")
            PostHogAnalytics.shared.startIfNeeded()
            StartupBreadcrumbLog.append("appDelegate.didFinish.posthog.complete")
        }
        startProductAnalytics()
        // `DisableTelemetry` (MDM) also stops the remote feature-flag fetch: it
        // carries the same anonymous install id, and flags then use their
        // built-in defaults.
        if !isRunningUnderXCTest, !ManagedDevicePolicy().isEnforced(.disableTelemetry) {
            CmuxFeatureFlags.shared.start()
        } else if !isRunningUnderXCTest {
            // Still load local overrides into the off-main snapshot that
            // `ChiefSettings.isAvailable` reads before session restore.
            _ = CmuxFeatureFlags.shared
        }

        let forceDuplicateLaunchObserver = env["CMUX_UI_TEST_ENABLE_DUPLICATE_LAUNCH_OBSERVER"] == "1"

        // UI tests frequently time out waiting for the main window if we do heavyweight
        // LaunchServices registration / single-instance enforcement synchronously at startup.
        // Skip these during XCTest (the app-under-test) so the window can appear quickly.
        if !isRunningUnderXCTest {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                StartupBreadcrumbLog.append("appDelegate.singleInstance.async.begin")
                self.scheduleLaunchServicesBundleRegistration()
                StartupBreadcrumbLog.append("appDelegate.singleInstance.launchServices.scheduled")
                self.enforceSingleInstance()
                self.observeDuplicateLaunches()
                StartupBreadcrumbLog.append("appDelegate.singleInstance.async.complete")
            }
        } else if forceDuplicateLaunchObserver {
            // Some UI regressions specifically exercise launch-observer behavior while still
            // running under XCTest. Allow an explicit opt-in for those cases only.
            DispatchQueue.main.async { [weak self] in
                self?.observeDuplicateLaunches()
            }
        }
        NSWindow.allowsAutomaticWindowTabbing = false
        disableNativeTabbingShortcut()
        if !isRunningUnderXCTest {
            ensureApplicationIcon()
        }
        if !isRunningUnderXCTest {
            configureUserNotifications()
            installMenuBarVisibilityObserver()
            syncApplicationPresentationPreferences()
            updateController.actionDelegate = self
            updateController.startUpdaterIfNeeded()
        }
        titlebarAccessoryController.start()
        windowDecorationsController.start()
        installMainWindowKeyObserver()
        refreshGhosttyGotoSplitShortcuts()
        installGhosttyConfigObserver()
        if !isRunningUnderXCTest {
            startGhosttyConfigLiveReload()
        }
        installGlobalFontMagnificationObserver()
        installWindowResponderSwizzles()
        installBrowserAddressBarFocusObservers()
        installShortcutMonitor()
        installShortcutDefaultsObserver()
        if !isRunningUnderXCTest {
            GlobalSearchCoordinator.shared.start()
            sentryStartMemoryContextRefresh()
        }
        SystemWideHotkeyController.shared.start()
        AgentHibernationController.shared.start()
        RendererRealizationController.shared.start()
        NSApp.servicesProvider = self

        StartupBreadcrumbLog.append("appDelegate.didFinish.bootstrap.begin")
        // Cover delegate lifecycles where SwiftUI has not called configure yet;
        // both methods are idempotent and the snapshot probe remains gated to
        // the missing-primary case.
        captureSessionLaunchStateIfNeeded(environment: env)
        prepareStartupSessionSnapshotIfNeeded()
        scheduleInitialMainWindowBootstrap(debugSource: "didFinishLaunching")
        StartupBreadcrumbLog.append("appDelegate.didFinish.complete")
#if DEBUG
        UpdateTestSupport(model: updateController.model, log: updateLog).applyIfNeeded()
        if env["CMUX_UI_TEST_MODE"] == "1" {
            let trigger = env["CMUX_UI_TEST_TRIGGER_UPDATE_CHECK"] ?? "<nil>"
            let feed = env["CMUX_UI_TEST_FEED_URL"] ?? "<nil>"
            updateLog.append("ui test env: trigger=\(trigger) feed=\(feed)")
        }
        if env["CMUX_UI_TEST_TRIGGER_UPDATE_CHECK"] == "1" {
            updateLog.append("ui test trigger update check detected")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                let windowIds = NSApp.windows.map { $0.identifier?.rawValue ?? "<nil>" }
                updateLog.append("ui test windows: count=\(NSApp.windows.count) ids=\(windowIds.joined(separator: ","))")
                if UpdateTestSupport(model: self.updateController.model, log: updateLog).performMockFeedCheckIfNeeded() {
                    return
                }
                self.checkForUpdates(nil)
            }
        }

        // In UI tests, `WindowGroup` occasionally fails to materialize a window quickly on the VM.
        // If there are no windows shortly after launch, force-create one so XCUITest can proceed.
        if isRunningUnderXCTest {
            if let rawVariant = env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_VARIANT"] {
                UserDefaults.standard.set(
                    BrowserImportHintSettings.variant(for: rawVariant).rawValue,
                    forKey: BrowserImportHintSettings.variantKey
                )
            }
            if let rawShow = env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_SHOW"] {
                UserDefaults.standard.set(
                    rawShow == "1",
                    forKey: BrowserImportHintSettings.showOnBlankTabsKey
                )
            }
            if let rawDismissed = env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_DISMISSED"] {
                UserDefaults.standard.set(
                    rawDismissed == "1",
                    forKey: BrowserImportHintSettings.dismissedKey
                )
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                // The SwiftUI WindowGroup's hidden bootstrap window may still
                // be present while the registered cmux.main window is being
                // created. Never treat that transient window as the UI-test
                // target: doing so can move/close the bootstrap window and
                // leave the real terminal window absent.
                if self.mainWindowsForVisibilityController().isEmpty {
                    self.openNewMainWindow(nil)
                }
                self.moveUITestWindowToTargetDisplayIfNeeded()
                NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
                // On headless CI runners, activate() silently fails (no GUI session).
                // Force windows visible so the terminal surface starts rendering.
                for window in self.mainWindowsForVisibilityController() {
                    window.orderFrontRegardless()
                }
                self.uiTestDiagnosticsWriter.write(stage: "afterForceWindow")
            }
            if env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_OPEN_BLANK_BROWSER"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    guard let self else { return }
                    _ = self.openBrowserAndFocusAddressBar(insertAtEnd: true)
                }
            }
            if env["CMUX_UI_TEST_BROWSER_IMPORT_HINT_OPEN_SETTINGS"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) { [weak self] in
                    self?.openPreferencesWindow(
                        debugSource: "uiTest.browserImportHint",
                        navigationTarget: .browser
                    )
                }
            }
            if env["CMUX_UI_TEST_BROWSER_IMPORT_AUTO_OPEN"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    self.browserDataImportCoordinator?.presentImportDialog()
                }
            }
        }
#endif
    }

#if DEBUG
    private func currentUITestRenderDiagnosticsForWriter() -> UITestDiagnosticsWriter.RenderDiagnostics? {
        guard let tabManager,
              let tabId = tabManager.selectedTabId,
              let workspace = tabManager.tabs.first(where: { $0.id == tabId }) else {
            return nil
        }

        let terminalPanel: TerminalPanel? = {
            if let inputPanel = workspace.focusedTerminalInputTarget()?.panel {
                return inputPanel
            }
            return workspace.panels.values.compactMap { $0 as? TerminalPanel }.first
        }()

        guard let terminalPanel else { return nil }
        let stats = terminalPanel.hostedView.debugRenderStats()
        return UITestDiagnosticsWriter.RenderDiagnostics(
            panelId: terminalPanel.id,
            drawCount: stats.drawCount,
            presentCount: stats.presentCount,
            lastPresentTime: stats.lastPresentTime,
            windowVisible: stats.windowOcclusionVisible,
            appIsActive: stats.appIsActive,
            desiredFocus: stats.desiredFocus,
            isFirstResponder: stats.isFirstResponder
        )
    }

    private func moveUITestWindowToTargetDisplayIfNeeded(attempt: Int = 0) {
        let env = ProcessInfo.processInfo.environment
        guard let rawDisplayID = env["CMUX_UI_TEST_TARGET_DISPLAY_ID"],
              let targetDisplayID = UInt32(rawDisplayID) else {
            return
        }

        guard let screen = NSScreen.screens.first(where: { $0.cmuxDisplayID == targetDisplayID }) else {
            if attempt < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.moveUITestWindowToTargetDisplayIfNeeded(attempt: attempt + 1)
                }
            }
            self.uiTestDiagnosticsWriter.write(stage: "targetDisplayMissing")
            return
        }

        guard let window = mainWindowsForVisibilityController().first else {
            if attempt < 20 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                    self?.moveUITestWindowToTargetDisplayIfNeeded(attempt: attempt + 1)
                }
            }
            self.uiTestDiagnosticsWriter.write(stage: "targetDisplayNoWindow")
            return
        }

        let visibleFrame = screen.visibleFrame
        let width = min(window.frame.width, max(visibleFrame.width - 80, 480))
        let height = min(window.frame.height, max(visibleFrame.height - 80, 360))
        let frame = NSRect(
            x: visibleFrame.midX - (width / 2),
            y: visibleFrame.midY - (height / 2),
            width: width,
            height: height
        ).integral

        window.setFrame(frame, display: true, animate: false)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
        if window.screen?.cmuxDisplayID != targetDisplayID, attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.moveUITestWindowToTargetDisplayIfNeeded(attempt: attempt + 1)
            }
            return
        }
        self.uiTestDiagnosticsWriter.write(stage: "afterMoveToTargetDisplay")
    }
#endif

    func applicationWillBecomeActive(_ notification: Notification) { if !hasVisibleMainTerminalWindow() { _ = mainWindowVisibilityController.orderFrontApplicationWindowsBeforeActivation(windows: mainWindowsForVisibilityController(), reason: .applicationWillBecomeActive) } }

    func applicationDidBecomeActive(_ notification: Notification) {
        PortScanner.shared.setTrackedAgentScanningPaused(false)
        let activationWindows = mainWindowsForVisibilityController()
        if mainWindowVisibilityController.finishPendingApplicationActivationRestore(windows: activationWindows, reason: .applicationDidBecomeActive) == nil, !hasVisibleMainTerminalWindow() {
            _ = mainWindowVisibilityController.restoreApplicationWindowsAfterActivation(windows: activationWindows, reason: .applicationDidBecomeActive)
        }
        MainWindowFrameReconciler().repair(
            displays: currentDisplayGeometries().available,
            windows: activationWindows,
            trigger: .applicationActivation
        )
        sentryBreadcrumb("app.didBecomeActive", category: "lifecycle", data: [
            "tabCount": tabManager?.tabs.count ?? 0
        ])
        if TelemetrySettings.enabledForCurrentLaunch && !isRunningUnderXCTestCached {
            refreshProductAnalyticsActivityContext()
            PostHogAnalytics.shared.trackActive(reason: "didBecomeActive")
        }
        // A Mac that slept through the reply nudge picks parked replies up here.
        PhoneReplyInboxCoordinator.shared.sweepSoon(reason: "app-activation")
        // Reconcile pairing on wake so an opted-in Mac resumes and an opted-out
        // Mac tears down any work that was in flight before sleep.
        MobileHostService.shared.syncToSettings()

        guard let notificationStore else { return }
        notificationStore.handleApplicationDidBecomeActive()
        guard let tabManager else { return }
        guard let target = notificationAttentionTargetOnActivation(tabManager: tabManager) else { return }
        guard notificationStore.hasUnreadNotification(
            forTabId: target.workspaceID,
            surfaceId: target.surfaceID
        ) else { return }

        if notificationStore.hasUnreadNotificationRequiringPaneFlash(
            forTabId: target.workspaceID,
            surfaceId: target.surfaceID
        ) {
            routeNotificationAttentionFlash(
                workspaceID: target.workspaceID,
                panelID: target.surfaceID,
                reason: .notificationArrival
            )
        }
        notificationStore.markRead(forTabId: target.workspaceID, surfaceId: target.surfaceID)
    }

    /// Sole caller of `NSApp.reply(toApplicationShouldTerminate:)`.
    private func replyToTerminateOnce(_ shouldTerminate: Bool) {
        guard !didReplyToTerminate else { return }
        didReplyToTerminate = true
        NSApp.reply(toApplicationShouldTerminate: shouldTerminate)
        terminateCleanupWatchdogTask?.cancel()
        terminateCleanupWatchdogTask = nil
        terminateOwnedCleanupTask = nil
        terminateCleanupPhase = nil
        // A cancelled quit ends this terminate request; the next quit must reply again.
        if !shouldTerminate {
            didReplyToTerminate = false
            isAwaitingTerminateCleanup = false
            // Sparkle's relaunch notice does not guarantee the quit; a later Cmd+Q
            // is a user quit again and must reach the confirmation.
            isRelaunchingForUpdate = false
        }
    }

    private func deferTerminateForOwnedCleanupAndFreshSnapshot(reason: String) -> Bool {
        let markedForKill = remoteTmuxController.windowsMarkedForKillOnClose()
        let simulatorCleanupTasks = SimulatorPanel.beginApplicationTerminationCleanup()
        let hasSudoApprovalRuntime = sudoApprovalCoordinator?.requiresShutdown == true
        // A mirror that owes tmux a goodbye is owned cleanup too. Without this the app can quit
        // with the deferred phase never running, and the remote half keeps the tmux client —
        // along with the per-window size claims that pin those windows for everyone else.
        let mirrorsOwingDetach = remoteTmuxController.connectionsOwingDeliberateDetach.count
        let hasOwnedRuntimeCleanup = !markedForKill.isEmpty
            || !simulatorCleanupTasks.isEmpty
            || mirrorsOwingDetach > 0
        let hasLocalTerminalSurfaces = hasLocalTerminalSurfacesForQuit
        guard hasOwnedRuntimeCleanup || hasLocalTerminalSurfaces
            || CloudNotificationSyncHub.shared.persistenceStore.hasPendingWrites else { return false }
        if !isAwaitingTerminateCleanup {
            isAwaitingTerminateCleanup = true
            terminateCleanupPhase = .ownedRuntimeCleanup
            StartupBreadcrumbLog.append(
                "appDelegate.shouldTerminate.cleanupLater",
                fields: [
                    "windows": String(markedForKill.count),
                    "simulatorPanels": String(simulatorCleanupTasks.count),
                    "mirrorsOwingDetach": String(mirrorsOwingDetach),
                    "freshAgentIndex": "1",
                    "sudoApproval": hasSudoApprovalRuntime ? "1" : "0",
                    "reason": reason,
                ]
            )
            let cleanupTask = Task { @MainActor [weak self] in
                guard let self else { return }
                // Before anything else: let go of the remote tmux clients, and wait for the
                // server to say it heard us. Everything after this stops transports, which is
                // what would otherwise swallow the goodbye.
                await self.remoteTmuxController.detachAllAwaitingExit()
                guard !Task.isCancelled else { return }
                if !markedForKill.isEmpty {
                    await self.remoteTmuxController.killMarkedSessionsBeforeTerminate()
                }
                guard !Task.isCancelled else { return }
                for cleanupTask in simulatorCleanupTasks {
                    await cleanupTask.value
                    guard !Task.isCancelled else { return }
                }
                let simulatorCleanupSucceeded = await TerminalController.shared
                    .simulatorCameraCleanupOwnershipScope
                    .waitForPendingCleanup()
                guard simulatorCleanupSucceeded else {
                    self.cancelTerminationAfterSimulatorCleanupFailure()
                    return
                }
                self.terminateCleanupPhase = .freshSnapshot
                let ttyDeviceBindings = self.currentSurfaceTTYDeviceBindings()
                // A complete census is useful when it is already warm, but it is
                // not worth holding AppKit's terminate-later run loop for a slow
                // process table. The cached shared index is still checked by the
                // exact PID-generation and ownership validation before any agent
                // receives a signal.
                let resumeIndexes = await ProcessDetectedResumeIndexes.loadFreshWithDeadline(
                    ttyDeviceBindings: ttyDeviceBindings,
                    processSnapshotService: self.processSnapshotService,
                    deadline: .milliseconds(750)
                )
                let indexesForQuit = resumeIndexes ?? ProcessDetectedResumeIndexes.cached(
                    restorableAgentIndex: SharedLiveAgentIndex.shared.index ?? .empty
                )
                StartupBreadcrumbLog.append(
                    "appDelegate.shouldTerminate.freshSnapshot",
                    fields: [
                        "source": resumeIndexes == nil ? "cached" : "fresh",
                        "deadline_ms": "750",
                    ]
                )
                guard !Task.isCancelled else { return }
                self.mainWindowLifecycleCoordinator
                    .cancelAllWindowlessRouteFreezeTasks()
                let savedForQuit = self.saveSessionSnapshot(
                    includeScrollback: true,
                    removeWhenEmpty: false,
                    restorableAgentIndex: indexesForQuit.restorableAgentIndex,
                    surfaceResumeBindingIndex: indexesForQuit.surfaceResumeBindingIndex
                )
                ClosedItemHistoryStore.shared.flushPendingSaves()
                self.terminateCleanupPhase = .agentTermination
                if savedForQuit {
                    await self.terminateAgentProcessesBeforeQuit(index: indexesForQuit.restorableAgentIndex)
                }
                guard !Task.isCancelled else { return }
                await CloudNotificationSyncHub.shared.persistenceStore.drain()
                self.terminationWatchdog.arm()
                self.replyToTerminateOnce(true)
            }
            terminateOwnedCleanupTask = cleanupTask
            // Remote SSH cleanup force-stops its subprocess on cancellation.
            // Simulator camera disable can legitimately consume its 120-second
            // worker deadline before durable simctl rollback begins. The
            // watchdog requests cancellation after that contract plus cleanup
            // headroom. It cancels the actual panel and rollback tasks, joins
            // rollback only for a bounded grace period, then explicitly cancels
            // this quit request. Once owned cleanup succeeds, the fresh agent-index
            // load is the only remaining work; its timeout falls back to cached
            // indexes and lets termination proceed without reporting cleanup failure.
            var cleanupDeadline: Duration
            if !simulatorCleanupTasks.isEmpty {
                cleanupDeadline = .seconds(155)
            } else if !markedForKill.isEmpty {
                cleanupDeadline = .milliseconds(8_500)
            } else {
                cleanupDeadline = .seconds(5)
            }
            if hasLocalTerminalSurfaces {
                cleanupDeadline = max(cleanupDeadline, .seconds(5) + AgentQuitTerminationCoordinator().budget)
            }
            terminateCleanupWatchdogTask?.cancel()
            terminateCleanupWatchdogTask = Task { @MainActor in
                try? await ContinuousClock().sleep(for: cleanupDeadline)
                guard !Task.isCancelled else { return }
                if self.terminateCleanupPhase == .agentTermination {
                    self.terminationWatchdog.arm()
                    await cleanupTask.value
                    return
                }
                cleanupTask.cancel()
                let disposition = Self.terminateCleanupDeadlineDisposition(
                    phase: self.terminateCleanupPhase,
                    hasOwnedRuntimeCleanup: hasOwnedRuntimeCleanup
                )
                guard disposition == .cancelTerminationAfterRuntimeCleanupFailure else {
                    if disposition == .persistCachedSnapshotAndTerminate {
                        _ = self.saveSessionSnapshotUsingCachedProcessDetectedIndexes(
                            includeScrollback: true,
                            removeWhenEmpty: false
                        )
                        ClosedItemHistoryStore.shared.flushPendingSaves()
                    }
                    self.terminationWatchdog.arm()
                    self.replyToTerminateOnce(true)
                    return
                }
                SimulatorPanel.cancelApplicationTerminationCleanup()
                let cleanupJoined = await TerminalController.shared
                    .simulatorCameraCleanupOwnershipScope
                    .cancelPendingCleanupAndWait(timeout: .seconds(5))
                StartupBreadcrumbLog.append(
                    "appDelegate.shouldTerminate.cleanupDeadline",
                    fields: ["rollbackJoined": cleanupJoined ? "1" : "0"]
                )
                self.cancelTerminationAfterSimulatorCleanupFailure()
            }
        }
        return true
    }

    private func cancelTerminationAfterSimulatorCleanupFailure() {
        guard isAwaitingTerminateCleanup else { return }
        StartupBreadcrumbLog.append(
            "appDelegate.shouldTerminate.simulatorCleanupFailed"
        )
        SimulatorPanel.cancelApplicationTerminationCleanup()
        isTerminatingApp = false
        isQuitWarningConfirmed = false
        replyToTerminateOnce(false)
        startSudoApprovalCoordinator()

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "dialog.simulatorCameraCleanupFailed.title",
            defaultValue: "Couldn’t Finish Simulator Cleanup"
        )
        alert.informativeText = String(
            localized: "dialog.simulatorCameraCleanupFailed.message",
            defaultValue: "cmux stayed open because it could not restore a Simulator app’s camera state. Quit again to retry cleanup."
        )
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
        _ = alert.runCmuxModal()
    }

    private func clearMarkedRemoteTmuxKills() {
        for windowId in remoteTmuxController.windowsMarkedForKillOnClose() {
            remoteTmuxController.consumeKillSessionsOnWindowClose(windowId: windowId)
        }
    }

    private func prepareForConfirmedAppTermination() {
        isTerminatingApp = true
        computerUseUXCoordinator.teardownForTermination()
        // Sudo broker observation and recovery must be released, but a slow
        // recovery join must not delay session persistence or AppKit termination.
        sudoApprovalCoordinator?.stopInBackgroundForTermination()
        // The terminate-later cleanup loads the authoritative agent index off-main and
        // persists it immediately before replying to AppKit.
        // The hard AppKit watchdog is armed immediately before the terminate
        // reply, after any owned asynchronous cleanup has finished. This keeps
        // the will-terminate gauntlet bounded without cutting rollback short.
    }

    private func presentQuitConfirmationAlert(
        ownsTerminateRequest: Bool,
        completion: @escaping QuitConfirmationAlertPresenter.Completion
    ) {
        guard activeQuitConfirmationAlertPresenter == nil else { return }
        let presenter = QuitConfirmationAlertPresenter { [weak self] response, suppressionState in
            guard let self else { return }
            self.activeQuitConfirmationAlertPresenter = nil
            self.activeQuitConfirmationOwnsTerminateRequest = false
            completion(response, suppressionState)
        }
        activeQuitConfirmationOwnsTerminateRequest = ownsTerminateRequest
        activeQuitConfirmationAlertPresenter = presenter
        presenter.present()
    }

    private func handleApplicationTerminateQuitConfirmationResponse(
        _ response: NSApplication.ModalResponse,
        suppressionState: NSControl.StateValue
    ) {
        if suppressionState == .on {
            QuitConfirmationStore(defaults: .standard).setEnabled(false)
        }

        let shouldQuit = response == .alertFirstButtonReturn
        if shouldQuit {
            prepareForConfirmedAppTermination()
            isQuitWarningConfirmed = true
            closeAllWebInspectorsBeforeAppTeardown()
            StartupBreadcrumbLog.append("appDelegate.shouldTerminate.reply", fields: ["shouldQuit": "1"])
            if deferTerminateForOwnedCleanupAndFreshSnapshot(reason: "confirmedDialog") {
                return
            }
        } else {
            // Reset so that the next quit attempt can show the dialog again.
            isTerminatingApp = false
            clearMarkedRemoteTmuxKills()
            StartupBreadcrumbLog.append("appDelegate.shouldTerminate.reply", fields: ["shouldQuit": "0"])
        }
        if shouldQuit {
            terminationWatchdog.arm()
        }
        replyToTerminateOnce(shouldQuit)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let reply = Self.pendingTerminateReply(
            isAwaitingTerminateCleanup: isAwaitingTerminateCleanup,
            hasActiveQuitConfirmation: activeQuitConfirmationAlertPresenter != nil,
            activeQuitConfirmationOwnsTerminateRequest: activeQuitConfirmationOwnsTerminateRequest
        ) {
            return reply
        }
        let buildFlavor = BuildFlavor.current
        let quitConfirmationStore = QuitConfirmationStore(defaults: .standard)
        let confirmQuitMode = quitConfirmationStore.confirmQuitMode
        let quitReason: QuitRequestReason = isRelaunchingForUpdate ? .updateRelaunch : Self.currentQuitRequestReason()
        let shouldEvaluateDirtyWorkspaces = Self.shouldEvaluateQuitConfirmationDirtyWorkspaces(
            isQuitWarningConfirmed: isQuitWarningConfirmed,
            buildFlavor: buildFlavor,
            confirmQuitMode: confirmQuitMode,
            quitReason: quitReason
        )
        let hasDirtyWorkspaces = shouldEvaluateDirtyWorkspaces
            ? hasQuitConfirmationDirtyWorkspaces()
            : false

        StartupBreadcrumbLog.append(
            "appDelegate.shouldTerminate.begin",
            fields: [
                "buildFlavor": buildFlavor.rawValue,
                "confirmQuitMode": confirmQuitMode.rawValue,
                "hasDirtyWorkspaces": hasDirtyWorkspaces ? "1" : "0",
                "dirtyWorkspaceScan": shouldEvaluateDirtyWorkspaces ? "performed" : "skipped",
                "quitReason": Self.breadcrumbName(for: quitReason),
                "quitWarningConfirmed": isQuitWarningConfirmed ? "1" : "0",
                "quitWarningEnabled": quitConfirmationStore.isEnabled ? "1" : "0"
            ]
        )

        // If the user already confirmed via the Cmd+Q shortcut warning dialog,
        // or policy skips the warning, avoid a second alert.
        if !quitConfirmationStore.shouldShowConfirmation(
            isQuitWarningConfirmed: isQuitWarningConfirmed,
            hasDirtyWorkspaces: hasDirtyWorkspaces,
            isDevBuild: buildFlavor == .dev,
            quitReason: quitReason
        ) {
            prepareForConfirmedAppTermination()
            closeAllWebInspectorsBeforeAppTeardown()
            let reason: String
            if quitReason != .user {
                reason = Self.breadcrumbName(for: quitReason)
            } else if isQuitWarningConfirmed {
                reason = "confirmed"
            } else if buildFlavor == .dev {
                reason = "devBuild"
            } else {
                reason = "policy"
            }
            // Finish Simulator rollback and any explicitly marked remote-session
            // kills before AppKit begins synchronous process teardown.
            if deferTerminateForOwnedCleanupAndFreshSnapshot(reason: reason) {
                return .terminateLater
            }
            terminationWatchdog.arm()
            StartupBreadcrumbLog.append("appDelegate.shouldTerminate.terminateNow", fields: ["reason": reason])
            return .terminateNow
        }

        // Show the same confirmation dialog used by the Cmd+Q shortcut path,
        // then reply asynchronously so we can return .terminateLater now.
        presentQuitConfirmationAlert(ownsTerminateRequest: true) { [weak self] response, suppressionState in
            self?.handleApplicationTerminateQuitConfirmationResponse(
                response,
                suppressionState: suppressionState
            )
        }
        StartupBreadcrumbLog.append("appDelegate.shouldTerminate.later")
        return .terminateLater
    }

    private static func breadcrumbName(for reason: QuitRequestReason) -> String {
        switch reason {
        case .user: return "user"
        case .sessionEnd: return "sessionEnd"
        case .updateRelaunch: return "updateRelaunch"
        }
    }

    /// Reads `kAEQuitReason` from the quit Apple Event AppKit is handling.
    /// Logout, restart, and shutdown set it; Cmd+Q and the menu do not.
    private static func currentQuitRequestReason() -> QuitRequestReason {
        guard let descriptor = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason)) else {
            return .user
        }
        // loginwindow sends the reason as typeType; accept typeEnumerated too.
        let code = descriptor.typeCodeValue != 0 ? descriptor.typeCodeValue : descriptor.enumCodeValue
        return QuitRequestReason(appleEventQuitReason: code)
    }

    @discardableResult
    private func closeAllWebInspectorsBeforeAppTeardown() -> Int {
        WebViewInspectorTeardown.closeAllInspectors(in: NSApp.windows)
    }
    func applicationWillTerminate(_ notification: Notification) {
        cloudWorkspaceOperationController?.cancelAll()
        StartupBreadcrumbLog.append("appDelegate.willTerminate.begin")
        agentChatTranscriptService.shutdown()
        // Backstop for any terminate path that did not route through
        // prepareForConfirmedAppTermination(). Normal confirmed termination has already
        // persisted a fresh index before AppKit receives its reply; do not overwrite that
        // snapshot with the stale-tolerant synchronous fallback here.
        // Apple's promised-pasteboard observer can fire before this delegate
        // method, so the primary arm above is what bounds #6758; this only
        // widens coverage to other entrypoints.
        let needsTerminationSnapshotBackstop = !isTerminatingApp
        isTerminatingApp = true
        mainWindowLifecycleCoordinator.cancelAllWindowlessRouteFreezeTasks()
        MemoryPressureMonitor.shared.stop()
        computerUseUXCoordinator.teardownForTermination()
        if needsTerminationSnapshotBackstop {
            _ = saveSessionSnapshotIncludingProcessDetectedIndexes(includeScrollback: true, removeWhenEmpty: false)
        }
        ClosedItemHistoryStore.shared.flushPendingSaves()
        terminationWatchdog.arm()
        sentryStopMemoryContextRefresh()
        // Plain quit detaches local ssh clients; explicit close already killed marked sessions.
        remoteTmuxController.detachAll()
        // Best-effort presence goodbye; unclean exits are covered by the
        // service's missed-heartbeat timeout.
        PresenceHeartbeatClient.shared.appWillTerminate()
        connectivityInvalidationSubscriberCoordinator.appWillTerminate()
        closeAllWebInspectorsBeforeAppTeardown()
        sessionAutosaveCoordinator.stop()
        CloudVMActionLauncher.shared.terminateAll()
        // No Cloud session survives the app, so neither does the tunnel.
        cloudTunnelCoordinator?.appWillTerminate()
        CmuxTuiSurfaceProviderRegistry.shared.terminateWireGuardHubForAppQuit()
        CmuxSSHURLProcessLauncher.shared.terminateAll()
        caffeineController.setEnabled(false)
        MobileHostService.shared.stop()
        TerminalController.shared.stopAutomationEngine()
        TerminalController.shared.stop(cleanupDiscoveryState: true)
        GhosttyApp.terminalPasteboard.cleanupAllOwnedTemporaryImageFiles()
        VSCodeServeWebController.shared.stop()
        BrowserProfileStore.shared.flushPendingSaves()
        ghosttyCrashBreadcrumbTask?.cancel()
        ghosttyCrashBreadcrumbTask = nil
        pendingCrashScanTask?.cancel()
        pendingCrashScanTask = nil
        sudoApprovalCoordinator?.cancelForImmediateTermination()
        notificationStore?.clearAll()
        GhosttyCrashBreadcrumb.markCleanExit()
        unregisterDisplayReconfigurationCallbackIfNeeded()
        StartupBreadcrumbLog.append("appDelegate.willTerminate.complete")
        enableSuddenTerminationIfNeeded()
        // Remove the unclean-launch sentinel only after the full termination
        // tail has completed; a teardown crash must remain recoverable next run.
        if didArmSessionLaunchSentinel {
            GhosttyCrashBreadcrumb.markSessionCleanExit()
        }
    }

    func applicationWillResignActive(_ notification: Notification) {
        guard !isTerminatingApp else { return }
        PortScanner.shared.setTrackedAgentScanningPaused(true)
        clearConfiguredShortcutChordState()
        if Self.shouldSaveSessionSnapshotOnApplicationResign(isTerminatingApp: isTerminatingApp) {
            saveSessionSnapshotAfterLoadingProcessDetectedIndexes(includeScrollback: false)
        }
    }

    func persistSessionForUpdateRelaunch() {
        isTerminatingApp = true
        mainWindowLifecycleCoordinator.cancelAllWindowlessRouteFreezeTasks()
        _ = saveSessionSnapshotUsingCachedProcessDetectedIndexes(
            includeScrollback: true,
            removeWhenEmpty: false
        )
        ClosedItemHistoryStore.shared.flushPendingSaves()
    }

    func configure(
        tabManager: TabManager,
        notificationStore: TerminalNotificationStore,
        sidebarState: SidebarState,
        settingsRuntime: SettingsRuntime,
        auth: MacAuthComposition,
        cloudMachinePinStore: CloudMachinePinStore,
        cloudWorkspaceCoordinator: CloudWorkspaceCoordinator,
        cloudWorkspaceOperationController: CloudWorkspaceOperationController,
        newMachineSheetPresenter: any NewMachineSheetPresenting,
        automationEngine: AutomationEngine,
        browserDataImportCoordinator: BrowserDataImportCoordinator,
        computerUseRuntimeService: ComputerUseRuntimeService,
        devicesRegistry: DeviceSurfaceProviderRegistry? = nil,
        computersService: HiveComputersService? = nil
    ) {
        captureSessionLaunchStateIfNeeded()
        self.tabManager = tabManager
        if let tabDragTransferRegistryStorage {
            precondition(
                tabDragTransferRegistryStorage === tabManager.tabDragTransferRegistry,
                "AppDelegate pane-transfer registry must match the initial TabManager"
            )
        }
        tabDragTransferRegistryStorage = tabManager.tabDragTransferRegistry
        // Adopt the bootstrap manager's coordinators so later windows share them.
        pullRequestProbeService = tabManager.pullRequestProbeService
        self.settingsRuntime = settingsRuntime
        self.notificationStore = notificationStore
        self.sidebarState = sidebarState
        self.auth = auth
        self.cloudMachinePinStore = cloudMachinePinStore
        self.cloudWorkspaceCoordinator = cloudWorkspaceCoordinator
        self.cloudWorkspaceOperationController = cloudWorkspaceOperationController
        self.deviceWorkspaceCreationCoordinator = makeDeviceWorkspaceCreationCoordinator(
            operations: cloudWorkspaceOperationController, catalog: .shared
        )
        self.newMachineSheetPresenter = newMachineSheetPresenter
        self.browserDataImportCoordinator = browserDataImportCoordinator
        self.computerUseRuntimeService = computerUseRuntimeService
        let cloudUploader = CloudTelemetryUploader(
            auth: auth.coordinator, baseURL: CloudTelemetryUploader.telemetryBaseURL, client: .current()
        )
        cloudUploader.attach(to: auth.coordinator.rateLimitTelemetry)
        Task { await cloudUploader.resumePending() }
        let cloudOperations = CloudOperationRecorder(uploader: cloudUploader, identity: { [weak coordinator = auth.coordinator] in
            coordinator?.authenticatedSessionIdentity
        })
        self.cloudOperations = cloudOperations
        let cloudTunnel = makeCloudTunnelCoordinator()
        cloudTunnelCoordinator = cloudTunnel
        CmuxTuiSurfaceProviderRegistry.shared.portAccess.coordinator = cloudTunnel
        let cloudReads = VMClient.bootstrap(
            auth: auth.coordinator,
            checkpointRenames: SurfaceCatalog.shared.cloudRenameCoordinator,
            operations: cloudOperations,
            telemetry: .live(),
            isCloudEnabled: { CloudMachinesFeature.offMainIsEnabled() }, isCloudAvailable: { CloudMachinesFeature.offMainIsAvailable() }
        )
        TerminalController.shared.cloudTunnel = cloudTunnel
        // Warms the New Machine sheet's plan and network catalog per signed-in
        // account so Cmd+Shift+Y never waits on the network.
        NewMachineSheetDataCache.bootstrap(auth: auth.coordinator)
        RemotesClient.bootstrap(auth: auth.coordinator)
        TeamsClient.bootstrap(auth: auth.coordinator)
        AIAccountsClient.bootstrap(auth: auth.coordinator)
        CoderouterClient.bootstrap(auth: auth.coordinator)
        MachineUsageClient.bootstrap(auth: auth.coordinator, operations: cloudOperations, readRequests: cloudReads)
        PhonePushClient.shared.configure(auth: auth.coordinator)
        MobileHostService.shared.configure(auth: auth.coordinator)
        caffeineController.onStateChange = { [weak self] enabled in
            self?.menuBarExtraController?.refreshForDebugControls()
            MobileHostService.emitEvent(
                topic: "caffeine.status.changed",
                payload: ["enabled": enabled]
            )
        }
        DeviceRegistryClient.shared.configure(auth: auth.coordinator)
        self.devicesRegistry = devicesRegistry
        if let devicesRegistry, let computersService {
            computersService.configure(auth: auth.coordinator)
            devicesRegistry.configure(auth: auth.coordinator, catalog: .shared, authorization: computersService)
        }
        configureWorkspacePresence(auth: auth.coordinator)
        PhoneReplyInboxClient.shared.configure(auth: auth.coordinator)
        PhoneReplyInboxCoordinator.shared.configure(client: PhoneReplyInboxClient.shared)
        // Relayed phone replies share the direct RPC paste-and-submit path,
        // including named Return-key submission and partial-success semantics.
        PhoneReplyInboxCoordinator.shared.injectTerminalInput = { [weak self] params, retargetsToLiveSurfaceOwner in
            guard let self else { return .permanentlyUndeliverable }
            let controller = TerminalController.shared
            // The inbox payload always carries a stable surface id. Resolve it
            // before entering the generic mobile RPC so a launch-time workspace
            // claim cannot route the reply to a stale manager.
            guard let routedParams = self.phoneReplyTerminalInputParams(
                params,
                retargetsToLiveSurfaceOwner: retargetsToLiveSurfaceOwner
            ) else {
                // A valid surface can be temporarily absent while a window,
                // Dock, or remote-tmux projection is being rebuilt. The inbox
                // has a server-side TTL, so keep that bounded retry alive;
                // malformed payloads are the only immediate permanent case.
                let hasValidSurfaceID = controller.v2UUID(params, "surface_id") != nil
                let hasWorkspaceID = controller.v2HasNonNullParam(params, "workspace_id")
                let hasValidWorkspaceID = controller.v2UUID(params, "workspace_id") != nil
                if !retargetsToLiveSurfaceOwner, !hasWorkspaceID {
                    return .permanentlyUndeliverable
                }
                guard hasValidSurfaceID,
                      (!hasWorkspaceID || hasValidWorkspaceID) else {
                    return .permanentlyUndeliverable
                }
                return .retryable
            }
            switch await controller.v2MobileTerminalPaste(params: routedParams) {
            case .ok:
                // `terminal.paste` applies the text before it attempts the
                // named key. A false `submitted` flag is therefore a partial
                // success, not a safe invitation to replay the whole reply:
                // doing so would duplicate text in the agent prompt. The
                // accepted paste is the durable delivery boundary; the user
                // can press Return manually if the key was rejected.
                return .delivered
            case .err(let code, _, _):
                if code == "input_queue_full" || code == "surface_unavailable" {
                    return .retryable
                }
                guard code == "not_found" else {
                    return .permanentlyUndeliverable
                }
                // A surface can be absent while startup/session restoration is
                // still rebuilding its workspace. Once that pass has finished,
                // a stable-surface lookup miss is authoritative and the parked
                // reply must be acknowledged instead of retrying until TTL.
                let restorationPending = !self.didAttemptStartupSessionRestore
                    || self.isApplyingSessionRestore
                return restorationPending ? .retryable : .permanentlyUndeliverable
            }
        }
        connectivityInvalidationSubscriberCoordinator.configure(auth: auth.coordinator)
        // DEV-only: auto-publish this Mac's attach route to the signed-in user's
        // pairedMacs backup so a fresh dev iOS build restores it (no manual host
        // entry). No-op on Release / when the flag is off.
        MacPairedMacBackupPublisher.shared.configure(auth: auth.coordinator)
        TerminalController.shared.attachAuth(coordinator: auth.coordinator, accountFlow: auth.accountFlow)
        TerminalController.shared.attachBrowserDataImportCoordinator(browserDataImportCoordinator)
        TerminalController.shared.attachCaffeineController(caffeineController)
        TerminalController.shared.agentChatTranscriptService = agentChatTranscriptService
        TerminalController.shared.attachAutomationEngine(automationEngine)
        automationEngine.start()
        if !isRunningUnderXCTest(ProcessInfo.processInfo.environment) {
            TerminalController.shared.startSimulatorMutationRecovery()
        }
        auth.start()
        ensureMobileWorkspaceListObserver(for: tabManager)
        MobileTerminalRenderObserver.shared.start()
        agentChatTranscriptService.start()
        SidebarAgentUsageCoordinator { [weak self] id in self?.tabManagerFor(tabId: id)?.workspacesById[id]?.sidebarMetadata }.start()
        installMobileHostSettingsObserver()
        installManagedPolicyEnforcement()
        scheduleGhosttyCrashBreadcrumbIfNeeded(notificationStore: notificationStore)
        startPaneMemoryGuardrailIfNeeded()
        disableSuddenTerminationIfNeeded()
        installLifecycleSnapshotObserversIfNeeded()
        // Seed so the first display change after launch can restore geometry.
        lastAppliedConfigurationSignature = currentDisplayConfigurationSignature()
        lastVisibleFrameFitTopologySignature = MainWindowVisibleFrameFitCore()
            .trustedTopologySignature(of: currentDisplayGeometries().available)
        prepareStartupSessionSnapshotIfNeeded()
        sessionAutosaveCoordinator.startIfNeeded()
        if !isRunningUnderXCTest(ProcessInfo.processInfo.environment) {
            startSessionScrollbackCheckpointsIfNeeded(environment: ProcessInfo.processInfo.environment)
        }
#if DEBUG
        setupJumpUnreadUITestIfNeeded()
        setupTerminalCmdClickUITestIfNeeded()
        setupGotoSplitUITestIfNeeded()
        setupBonsplitTabDragUITestIfNeeded()
        setupTerminalViewportUITestIfNeeded()
        setupMultiWindowNotificationsUITestIfNeeded()
        setupDisplayResolutionUITestDiagnosticsIfNeeded()
        setupPortalStatsUITestDiagnosticsIfNeeded()

        let env = ProcessInfo.processInfo.environment
        if isRunningUnderXCTest(env) || env["CMUX_UI_TEST_MODE"] == "1" {
            uiTestSocketSanityCoordinator.scheduleIfNeeded(environment: env)
            // Read `shared` here, on the main actor; the script runs its
            // commands off it through the nonisolated line handler.
            let controller = TerminalController.shared
            UITestSocketCommandScript.runIfRequested(environment: env) {
                controller.handleSocketLine($0)
            }
        }
        // Best-effort one-time migration: a value previously stored in the
        // legacy ~/.config/cmux/dev-window-display file moves into the shared
        // cmux.json (app.devWindowDisplay) so an existing dev-display default
        // keeps working. No-op when already set or the legacy file is absent.
        Task { await DevWindowDisplayDefault.migrateLegacyFileIfNeeded(runtime: settingsRuntime) }
#endif
    }

    private func pendingCrashScanTaskIfNeeded() -> Task<GhosttyCrashBreadcrumb.PendingCrash?, Never> {
        if let pendingCrashScanTask {
            return pendingCrashScanTask
        }
        let task = Task {
            let pendingCrash = await GhosttyCrashBreadcrumb.pendingCrashFromDefaultStorage()
            if let pendingCrash {
                // Mirror the previous run's crash into PostHog Error Tracking
                // so crash rate is comparable by app version (#12717).
                PostHogAnalytics.shared.captureCrashException(pendingCrash: pendingCrash)
            }
            return pendingCrash
        }
        pendingCrashScanTask = task
        return task
    }

    private func startSudoApprovalCoordinator() {
        sudoApprovalCoordinator?.start { error in
            sudoApprovalLogger.error(
                "startup failed: \(String(describing: error), privacy: .private)"
            )
#if DEBUG
            cmuxDebugLog("sudo.approval.start failed error=\(String(describing: error))")
#endif
        }
    }

    private func scheduleGhosttyCrashBreadcrumbIfNeeded(notificationStore: TerminalNotificationStore) {
        guard !didScheduleGhosttyCrashBreadcrumbCheck else { return }
        didScheduleGhosttyCrashBreadcrumbCheck = true
        let pendingCrashScanTask = pendingCrashScanTaskIfNeeded()

        ghosttyCrashBreadcrumbTask = Task { @MainActor [weak self, weak notificationStore] in
            defer { self?.ghosttyCrashBreadcrumbTask = nil }
            guard let pendingCrash = await pendingCrashScanTask.value,
                  !Task.isCancelled,
                  let notificationStore else { return }
            notificationStore.addNotification(
                tabId: GhosttyCrashBreadcrumb.notificationTabId,
                surfaceId: nil,
                title: String(
                    localized: "crashBreadcrumb.title",
                    defaultValue: "cmux crashed during your last session"
                ),
                subtitle: String(
                    localized: "crashBreadcrumb.subtitle",
                    defaultValue: "Diagnostic file saved"
                ),
                body: String(
                    localized: "crashBreadcrumb.body",
                    defaultValue: "Diagnostic file saved. Click to reveal it in Finder."
                ),
                clickAction: .revealInFinder(path: pendingCrash.fileURL.path)
            )
            GhosttyCrashBreadcrumb.markShown(pendingCrash)
        }
    }

#if DEBUG
    private func setupTerminalCmdClickUITestIfNeeded() {
        guard !didSetupTerminalCmdClickUITest else { return }

        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_SETUP"] == "1" else {
            cmuxDebugLog("cmdclick.ui.setup skip reason=env_missing tag=\(env["CMUX_TAG"] ?? "nil")")
            return
        }
        guard let manifestPath = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !manifestPath.isEmpty else {
            cmuxDebugLog("cmdclick.ui.setup skip reason=missing_manifest_path")
            return
        }
        didSetupTerminalCmdClickUITest = true
        guard let fixtureDirectory = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_FIXTURE_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !fixtureDirectory.isEmpty else {
            cmuxDebugLog("cmdclick.ui.setup error reason=missing_fixture_dir manifest=\(manifestPath)")
            writeTerminalCmdClickUITestData(at: manifestPath, updates: [
                "setupError": "Missing fixture directory"
            ])
            return
        }
        let commandPath = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_COMMAND_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let screenshotDirectory = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_SCREENSHOT_DIR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let displayMode = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_DISPLAY_MODE"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lineFormat = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_LINE_FORMAT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let mouseReportingEnabled = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_MOUSE_REPORTING"] == "1"
        let linePrefix = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_LINE_PREFIX"] ?? ""
        let displaySuffix = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_DISPLAY_SUFFIX"] ?? ""
        let displayAsAbsolutePath = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_DISPLAY_AS_ABSOLUTE_PATH"] == "1"
        // The printed path must not exist under the cwd (it may elsewhere, such as the git root).
        let skipFixtureFile = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_SKIP_FIXTURE_FILE"] == "1"
        // Moves the shell itself into the fixture: links resolve against the
        // cwd the shell reports, which outranks the panel directory set below.
        let changeShellDirectory = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_CD_FIXTURE"] == "1"
        if let rawOpenSupportedFiles = env["CMUX_UI_TEST_OPEN_SUPPORTED_FILES_IN_CMUX"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOpenSupportedFiles.isEmpty {
            FileRouteSettingsStore(defaults: .standard).setSupportedFileRouteEnabled(rawOpenSupportedFiles == "1")
        }
        if let rawOpenMarkdown = env["CMUX_UI_TEST_OPEN_MARKDOWN_IN_CMUX_VIEWER"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !rawOpenMarkdown.isEmpty {
            FileRouteSettingsStore(defaults: .standard).setMarkdownRouteEnabled(rawOpenMarkdown == "1")
        }
        let extraFileNamesJSON = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_EXTRA_FILE_NAMES_JSON"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let fileName = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_FILE_NAME"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedFileName = (fileName?.isEmpty == false) ? fileName! : "Cmd Click Fixture.txt"
        let fixtureDirectoryURL = URL(fileURLWithPath: fixtureDirectory, isDirectory: true)
        let expectedFileURL = fixtureDirectoryURL.appendingPathComponent(resolvedFileName)
        let siblingFileURL = fixtureDirectoryURL.appendingPathComponent("OtherFile")
        let extraFileNames: [String]
        if let extraFileNamesJSON,
           let data = extraFileNamesJSON.data(using: .utf8),
           let values = try? JSONSerialization.jsonObject(with: data) as? [String] {
            extraFileNames = values
        } else {
            extraFileNames = []
        }
        let escapedToken = resolvedFileName.replacingOccurrences(of: " ", with: "\\ ")
        let baseDisplayToken = displayAsAbsolutePath ? expectedFileURL.path : resolvedFileName
        let resolvedDisplayMode = (displayMode == "raw") ? "raw" : "escaped"
        let resolvedLineFormat: String
        switch lineFormat {
        case "log":
            resolvedLineFormat = "log"
        case "alt_screen_log":
            resolvedLineFormat = "alt_screen_log"
        case "osc8":
            resolvedLineFormat = "osc8"
        case "url":
            resolvedLineFormat = "url"
        case "reference":
            resolvedLineFormat = "reference"
        default:
            resolvedLineFormat = "grid"
        }
        cmuxDebugLog(
            "cmdclick.ui.setup start manifest=\(manifestPath) fixture=\(fixtureDirectory) " +
                "command=\(commandPath ?? "nil") display=\(resolvedDisplayMode) " +
                "lineFormat=\(resolvedLineFormat) " +
                "mouseReporting=\(mouseReportingEnabled ? 1 : 0) " +
                "file=\(resolvedFileName)"
        )
        func singleQuotedShellLiteral(_ text: String) -> String {
            text.replacingOccurrences(of: "'", with: "'\"'\"'")
        }
        let displayToken: String
        let shellCommand: String
        // DECSET 1000 is the terminal protocol state tmux enables for
        // `set -g mouse on`. Driving that state directly keeps this test
        // hermetic while exercising the same Ghostty mouse-reporting gate.
        let mouseReportingCommand = mouseReportingEnabled ? "printf '\\033[?1000h'; " : ""
        switch resolvedLineFormat {
        case "osc8":
            displayToken = resolvedFileName
            let escapedDisplayToken = singleQuotedShellLiteral(displayToken)
            let escapedURL = singleQuotedShellLiteral(expectedFileURL.absoluteString)
            shellCommand = "clear\r\(mouseReportingCommand)for i in $(seq 1 48); do printf '\\033]8;;%s\\033\\\\%s\\033]8;;\\033\\\\\\n' '\(escapedURL)' '\(escapedDisplayToken)'; done\r"
        case "url":
            displayToken = "https://github.com"
            let shellBlockLine = singleQuotedShellLiteral(displayToken)
            shellCommand = "clear\r\(mouseReportingCommand)for i in $(seq 1 48); do printf '%s\\n' '\(shellBlockLine)'; done\r"
        case "reference":
            // A GitHub reference is not a path and not a URL ghostty matches,
            // so the fixture prints the token on its own and lets cmux's own
            // recognizer be the only thing that can act on it.
            let rawReferenceToken = env["CMUX_UI_TEST_TERMINAL_CMD_CLICK_REFERENCE_TOKEN"]?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            displayToken = rawReferenceToken.isEmpty ? "#847" : rawReferenceToken
            let shellBlockLine = singleQuotedShellLiteral(displayToken)
            shellCommand = "clear\r\(mouseReportingCommand)for i in $(seq 1 48); do printf '%s\\n' '\(shellBlockLine)'; done\r"
        case "log":
            displayToken = "\(baseDisplayToken)\(displaySuffix)"
            let blockLine = "\(linePrefix)\(displayToken)"
            let shellBlockLine = singleQuotedShellLiteral(blockLine)
            let changeDirectoryCommand = changeShellDirectory
                ? "cd '\(singleQuotedShellLiteral(fixtureDirectory))'\r"
                : ""
            shellCommand = "\(changeDirectoryCommand)clear\r\(mouseReportingCommand)for i in $(seq 1 48); do printf '%s\\n' '\(shellBlockLine)'; done\r"
        case "alt_screen_log":
            displayToken = "\(baseDisplayToken)\(displaySuffix)"
            let blockLine = "\(linePrefix)\(displayToken)"
            let shellBlockLine = singleQuotedShellLiteral(blockLine)
            shellCommand = "clear\rprintf '\\033[?1049h\\033[H\\033[2J'; \(mouseReportingCommand)for i in $(seq 1 48); do printf '%s\\n' '\(shellBlockLine)'; done\r"
        default:
            switch resolvedDisplayMode {
            case "raw":
                displayToken = "\(baseDisplayToken)\(displaySuffix)"
                let blockLine = "\(displayToken)    OtherFile"
                let shellBlockLine = singleQuotedShellLiteral(blockLine)
                shellCommand = "clear\r\(mouseReportingCommand)for i in $(seq 1 48); do printf '%s\\n' '\(shellBlockLine)'; done\r"
            default:
                displayToken = "\(escapedToken)\(displaySuffix)"
                let blockLine = Array(repeating: displayToken, count: 3).joined(separator: " ")
                let shellBlockLine = singleQuotedShellLiteral(blockLine)
                shellCommand = "clear\r\(mouseReportingCommand)for i in $(seq 1 48); do printf '%s\\n' '\(shellBlockLine)'; done\r"
            }
        }
        let deadline = Date().addingTimeInterval((commandPath?.isEmpty == false) ? 60.0 : 20.0)
        var seeded = false
        var resolved = false
        var tokenPointPayload: [String: Any]?
        var observers: [NSObjectProtocol] = []
        var lastHandledCommandID: String?
        var screenshotSequence = 0

        func rectPayload(_ rect: CGRect) -> [String: Double] {
            [
                "x": rect.origin.x,
                "y": rect.origin.y,
                "width": rect.size.width,
                "height": rect.size.height
            ]
        }

        func pointPayload(x: CGFloat, yFromTop: CGFloat) -> [String: Double] {
            [
                "x": x,
                "y": yFromTop
            ]
        }

        func doubleValue(_ value: Any?) -> Double? {
            if let value = value as? Double {
                return value
            }
            if let value = value as? NSNumber {
                return value.doubleValue
            }
            return nil
        }

        func pointFromPayload(_ key: String, in terminalPanel: TerminalPanel) -> NSPoint? {
            guard let payload = tokenPointPayload?[key] as? [String: Any],
                  let x = doubleValue(payload["x"]),
                  let yFromTop = doubleValue(payload["y"]) else {
                return nil
            }

            let clampedX = min(max(CGFloat(x), 1), max(terminalPanel.hostedView.bounds.width - 1, 1))
            let clampedYFromTop = min(
                max(CGFloat(yFromTop), 1),
                max(terminalPanel.hostedView.bounds.height - 1, 1)
            )
            return NSPoint(
                x: clampedX,
                y: terminalPanel.hostedView.bounds.height - clampedYFromTop
            )
        }

        func pointForTokenColumnOffset(_ offset: Int, in terminalPanel: TerminalPanel) -> NSPoint? {
            guard let selectionStart = pointFromPayload("tokenSelectionStartInTerminal", in: terminalPanel),
                  let tokenCellMetrics = tokenPointPayload?["tokenCellMetrics"] as? [String: Any],
                  let cellWidth = doubleValue(tokenCellMetrics["cellWidth"]) else {
                return nil
            }

            let unclampedX = selectionStart.x + (CGFloat(offset) * CGFloat(cellWidth))
            let clampedX = min(max(unclampedX, 1), max(terminalPanel.hostedView.bounds.width - 1, 1))
            return NSPoint(x: clampedX, y: selectionStart.y)
        }

        func commandPoint(
            from command: [String: Any],
            defaultPayloadKey: String,
            in terminalPanel: TerminalPanel
        ) -> NSPoint? {
            if let tokenColumnOffset = command["tokenColumnOffset"] as? Int {
                return pointForTokenColumnOffset(tokenColumnOffset, in: terminalPanel)
            }
            if let tokenColumnOffset = command["tokenColumnOffset"] as? NSNumber {
                return pointForTokenColumnOffset(tokenColumnOffset.intValue, in: terminalPanel)
            }
            return pointFromPayload(defaultPayloadKey, in: terminalPanel)
        }

        func loadCommand(at path: String) -> [String: Any]? {
            let url = URL(fileURLWithPath: path)
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            return object
        }

        func tokenPoints(in terminalPanel: TerminalPanel, visibleText: String) -> [String: Any]? {
            guard let surface = terminalPanel.surface.surface else { return nil }
            let bounds = terminalPanel.hostedView.bounds
            guard bounds.width > 0, bounds.height > 0 else { return nil }

            let size = ghostty_surface_size(surface)
            let rows = max(Int(size.rows), 1)
            let cols = max(Int(size.columns), 1)
            let debugCellSize = terminalPanel.hostedView.debugCellSize
            let cellWidth = debugCellSize.width > 0 ? debugCellSize.width : CGFloat(size.cell_width_px)
            let cellHeight = debugCellSize.height > 0 ? debugCellSize.height : CGFloat(size.cell_height_px)
            guard cellWidth > 0, cellHeight > 0 else { return nil }

            let xInset = max(0, (bounds.width - (CGFloat(cols) * cellWidth)) / 2)
            let yInset = max(0, (bounds.height - (CGFloat(rows) * cellHeight)) / 2)
            let pointClampX: (CGFloat) -> CGFloat = { x in
                min(bounds.width - 4, max(4, x))
            }
            let pointClampY: (CGFloat) -> CGFloat = { y in
                min(bounds.height - 4, max(4, y))
            }

            let rawVisibleLines = visibleText.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let visibleLines = rawVisibleLines.count > rows ? Array(rawVisibleLines.suffix(rows)) : rawVisibleLines
            let rowOffset = max(0, rows - visibleLines.count)

            var matchedRowFromTop: Int?
            var matchedColumnStart: Int?
            var matchedColumnEnd: Int?
            var matchedLine = ""
            var matchingLines: [(lineIndex: Int, line: String, ranges: [Range<String.Index>])] = []

            for (lineIndex, line) in visibleLines.enumerated() {
                var searchStart = line.startIndex
                var ranges: [Range<String.Index>] = []
                while searchStart < line.endIndex,
                      let range = line.range(of: displayToken, range: searchStart..<line.endIndex) {
                    ranges.append(range)
                    searchStart = range.upperBound
                }
                if !ranges.isEmpty {
                    matchingLines.append((lineIndex, line, ranges))
                }
            }

            if !matchingLines.isEmpty {
                let selectedLine = matchingLines[matchingLines.count / 2]
                let selectedRange = selectedLine.ranges[selectedLine.ranges.count / 2]
                let startColumn = selectedLine.line.distance(from: selectedLine.line.startIndex, to: selectedRange.lowerBound)
                let endColumnExclusive = selectedLine.line.distance(from: selectedLine.line.startIndex, to: selectedRange.upperBound)
                if startColumn < cols {
                    matchedRowFromTop = rowOffset + selectedLine.lineIndex
                    matchedColumnStart = startColumn
                    matchedColumnEnd = max(startColumn, endColumnExclusive - 1)
                    matchedLine = selectedLine.line
                }
            }

            guard let matchedRowFromTop,
                  let matchedColumnStart,
                  let matchedColumnEnd else {
                return [
                    "tokenLayoutMatch": "0",
                    "tokenCellMetrics": [
                        "cellWidth": cellWidth,
                        "cellHeight": cellHeight,
                        "columns": cols,
                        "rows": rows,
                        "xInset": xInset,
                        "yInset": yInset,
                        "visibleLineCount": visibleLines.count
                    ]
                ]
            }

            let yFromTop = pointClampY(yInset + (CGFloat(matchedRowFromTop) * cellHeight) + (cellHeight / 2))
            let startX = pointClampX(xInset + (CGFloat(matchedColumnStart) * cellWidth) + (cellWidth / 2))
            let endX = pointClampX(xInset + (CGFloat(matchedColumnEnd) * cellWidth) + (cellWidth / 2))
            let hitX = pointClampX(startX + min(cellWidth * 2, max(0, endX - startX)))
            return [
                "tokenHitPointInTerminal": pointPayload(x: hitX, yFromTop: yFromTop),
                "tokenSelectionStartInTerminal": pointPayload(x: startX, yFromTop: yFromTop),
                "tokenSelectionEndInTerminal": pointPayload(x: endX, yFromTop: yFromTop),
                "tokenQuicklookWord": displayToken,
                "tokenLayoutMatch": "1",
                "tokenCellMetrics": [
                    "cellWidth": cellWidth,
                    "cellHeight": cellHeight,
                    "columns": cols,
                    "rows": rows,
                    "xInset": xInset,
                    "yInset": yInset,
                    "visibleLineCount": visibleLines.count,
                    "matchedRowFromTop": matchedRowFromTop,
                    "matchedColumnStart": matchedColumnStart,
                    "matchedColumnEnd": matchedColumnEnd,
                    "matchedLine": matchedLine
                ]
            ]
        }

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            terminalCmdClickUITestPoller?.cancel()
            terminalCmdClickUITestPoller = nil
        }

        func writeState(
            terminalPanel: TerminalPanel?,
            window: NSWindow?,
            ready: Bool,
            setupError: String? = nil,
            additionalPayload: [String: Any] = [:]
        ) {
            var payload: [String: Any] = [
                "ready": ready ? "1" : "0",
                "escapedToken": escapedToken,
                "displayMode": resolvedDisplayMode,
                "lineFormat": resolvedLineFormat,
                "displayToken": displayToken,
                "fileName": resolvedFileName,
                "expectedPath": expectedFileURL.path,
                "fixtureDirectory": fixtureDirectoryURL.path
            ]
            if let terminalPanel {
                let terminalFrame = terminalPanel.hostedView.debugPortalFrameInWindow
                payload["surfaceId"] = terminalPanel.id.uuidString
                payload["terminalVisibleInUI"] = terminalPanel.hostedView.debugPortalVisibleInUI ? "1" : "0"
                payload["terminalFrameInWindow"] = rectPayload(terminalFrame)
                if mouseReportingEnabled {
                    payload["mouseReportingCaptured"] = terminalPanel.surface.surface.map {
                        ghostty_surface_mouse_captured($0) ? "1" : "0"
                    } ?? "0"
                }
            }
            if let window {
                payload["windowFrame"] = rectPayload(window.frame)
                payload["windowVisible"] = window.isVisible ? "1" : "0"
            }
            if let setupError {
                payload["setupError"] = setupError
            }
            if let tokenPointPayload {
                for (key, value) in tokenPointPayload {
                    payload[key] = value
                }
            }
            for (key, value) in additionalPayload {
                payload[key] = value
            }
            writeTerminalCmdClickUITestData(at: manifestPath, updates: payload)
        }

        func resizeWindowIfNeeded(_ window: NSWindow) {
            let screenFrame = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            guard let screenFrame else { return }
            let targetSize = NSSize(
                width: min(960, screenFrame.width - 80),
                height: min(720, screenFrame.height - 80)
            )
            let targetOrigin = NSPoint(
                x: screenFrame.minX + 40,
                y: screenFrame.maxY - 40 - targetSize.height
            )
            let targetFrame = NSRect(origin: targetOrigin, size: targetSize)
            if !window.frame.equalTo(targetFrame) {
                window.setFrame(targetFrame, display: true)
            }
        }

        func safeScreenshotLabel(_ label: String) -> String {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
            let scalars = label.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" }
            let cleaned = String(scalars).trimmingCharacters(in: CharacterSet(charactersIn: "-_."))
            return cleaned.isEmpty ? "capture" : cleaned
        }

        @MainActor
        func captureWindowSnapshotIfRequested(label: String, window: NSWindow) -> String? {
            guard let screenshotDirectory,
                  !screenshotDirectory.isEmpty,
                  let contentView = window.contentView else {
                return nil
            }
            let bounds = contentView.bounds
            guard !bounds.isEmpty,
                  let bitmap = contentView.bitmapImageRepForCachingDisplay(in: bounds) else {
                return nil
            }
            contentView.cacheDisplay(in: bounds, to: bitmap)
            guard let data = bitmap.representation(using: .png, properties: [:]) else {
                return nil
            }
            do {
                let directoryURL = URL(fileURLWithPath: screenshotDirectory, isDirectory: true)
                try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
                let sequence = String(format: "%03d", screenshotSequence)
                screenshotSequence += 1
                let fileURL = directoryURL
                    .appendingPathComponent("\(sequence)-\(safeScreenshotLabel(label)).png")
                try data.write(to: fileURL, options: .atomic)
                return fileURL.path
            } catch {
                cmuxDebugLog("cmdclick.ui.snapshot failed label=\(label) error=\(error.localizedDescription)")
                return nil
            }
        }

        func cmdClickUITestTerminalPanel(in workspace: Workspace?) -> TerminalPanel? {
            guard let workspace else { return nil }
            if let inputPanel = workspace.focusedTerminalInputTarget()?.panel {
                return inputPanel
            }
            return workspace.panels.values
                .compactMap { $0 as? TerminalPanel }
                .first { panel in
                    panel.surface.isViewInWindow &&
                        panel.hostedView.debugPortalVisibleInUI &&
                        !panel.hostedView.debugPortalFrameInWindow.isEmpty
                }
        }

        @MainActor
        func executePendingCommandIfNeeded(
            workspace: Workspace,
            terminalPanel: TerminalPanel,
            window: NSWindow
        ) {
            guard let commandPath,
                  !commandPath.isEmpty,
                  let command = loadCommand(at: commandPath),
                  let commandID = command["id"] as? String,
                  commandID != lastHandledCommandID else {
                return
            }

            let action = (command["action"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var payload: [String: Any] = [
                "lastCommandId": commandID,
                "lastCommandAction": action,
                "lastCommandSucceeded": "0"
            ]

            switch action {
            case "hover_token":
                guard let hitPoint = commandPoint(
                    from: command,
                    defaultPayloadKey: "tokenHitPointInTerminal",
                    in: terminalPanel
                ) else {
                    payload["lastCommandError"] = "Missing command point"
                    break
                }

                let result = terminalPanel.hostedView.debugSimulateCommandHoverDetails(at: hitPoint)
                payload["lastCommandResult"] = result
                payload["lastCommandHoverActive"] = result["hoverActive"]
                if let resolvedPath = result["resolvedPath"] as? String {
                    payload["lastCommandResolvedPath"] = resolvedPath
                    payload["lastCommandSucceeded"] = "1"
                } else if let error = result["error"] as? String {
                    payload["lastCommandError"] = error
                } else {
                    payload["lastCommandError"] = "Command hover did not resolve a path"
                }

            case "cmd_click_token":
                guard let hitPoint = commandPoint(
                    from: command,
                    defaultPayloadKey: "tokenHitPointInTerminal",
                    in: terminalPanel
                ) else {
                    payload["lastCommandError"] = "Missing command point"
                    break
                }

                let result = terminalPanel.hostedView.debugSimulateCommandClick(at: hitPoint)
                payload["lastCommandResult"] = result
                if let openedPath = result["openedPath"] as? String {
                    payload["lastCommandOpenedPath"] = openedPath
                    let canonicalOpenedPath = (openedPath as NSString).resolvingSymlinksInPath
                    let openedInFilePreview = workspace.panels.values.contains { panel in
                        guard let filePreview = panel as? FilePreviewPanel else { return false }
                        return (filePreview.filePath as NSString).resolvingSymlinksInPath == canonicalOpenedPath
                    }
                    let openedInMarkdownViewer = workspace.panels.values.contains { panel in
                        guard let markdown = panel as? MarkdownPanel else { return false }
                        return (markdown.filePath as NSString).resolvingSymlinksInPath == canonicalOpenedPath
                    }
                    payload["lastCommandOpenedInFilePreview"] = openedInFilePreview ? "1" : "0"
                    payload["lastCommandOpenedInMarkdownViewer"] = openedInMarkdownViewer ? "1" : "0"
                    payload["lastCommandSucceeded"] = "1"
                } else if let error = result["error"] as? String {
                    payload["lastCommandError"] = error
                } else {
                    payload["lastCommandError"] = "Command click did not open a path"
                }

            case "stationary_cmd_click_token":
                guard let hitPoint = commandPoint(
                    from: command,
                    defaultPayloadKey: "tokenHitPointInTerminal",
                    in: terminalPanel
                ) else {
                    payload["lastCommandError"] = "Missing command point"
                    break
                }

                let capturePath = ProcessInfo.processInfo.environment["CMUX_UI_TEST_CAPTURE_OPEN_URL_PATH"]
                let beforeURLCount = capturePath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?
                    .split(separator: "\n").count ?? 0
                let result = terminalPanel.hostedView.debugSimulateStationaryCommandClick(at: hitPoint)
                payload["lastCommandResult"] = result
                let openedURLs = capturePath.flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?
                    .split(separator: "\n").map(String.init) ?? []
                if openedURLs.count > beforeURLCount, let openedURL = openedURLs.last {
                    payload["lastCommandOpenedURL"] = openedURL
                    payload["lastCommandSucceeded"] = "1"
                } else if let error = result["error"] as? String {
                    payload["lastCommandError"] = error
                } else {
                    payload["lastCommandError"] = "Stationary command click did not open a URL"
                }

            case "report_state":
                // What the clicks opened once deferred routing settled: cmux
                // viewer panels and any URL the open-url path handed out.
                payload["lastCommandMarkdownPaths"] = workspace.panels.values
                    .compactMap { ($0 as? MarkdownPanel)?.filePath }
                payload["lastCommandFilePreviewPaths"] = workspace.panels.values
                    .compactMap { ($0 as? FilePreviewPanel)?.filePath }
                let capturePath = ProcessInfo.processInfo.environment["CMUX_UI_TEST_CAPTURE_OPEN_URL_PATH"]
                payload["lastCommandOpenedURLs"] = capturePath
                    .flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }?
                    .split(separator: "\n").map(String.init) ?? []
                payload["lastCommandSucceeded"] = "1"

            case "select_token_and_hold_command":
                guard let selectionStart = pointFromPayload("tokenSelectionStartInTerminal", in: terminalPanel),
                      let selectionEnd = pointFromPayload("tokenSelectionEndInTerminal", in: terminalPanel) else {
                    payload["lastCommandError"] = "Missing token selection points"
                    break
                }

                let selectionActive = terminalPanel.hostedView.debugSimulateSelection(
                    from: selectionStart,
                    to: selectionEnd
                )
                let hoverSuppressed = terminalPanel.hostedView.debugSimulateCommandHover(at: selectionEnd)
                payload["lastCommandSelectionActive"] = selectionActive ? "1" : "0"
                payload["lastCommandHoverSuppressed"] = hoverSuppressed ? "1" : "0"
                if selectionActive && hoverSuppressed {
                    payload["lastCommandSucceeded"] = "1"
                } else {
                    payload["lastCommandError"] = "Selection or hover suppression failed"
                }

            case "capture_window":
                let label = (command["label"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let path = captureWindowSnapshotIfRequested(
                    label: label?.isEmpty == false ? label! : "capture",
                    window: window
                ) {
                    payload["lastCommandScreenshotPath"] = path
                    payload["lastCommandSucceeded"] = "1"
                } else {
                    payload["lastCommandError"] = "Window screenshot capture unavailable"
                }

            default:
                payload["lastCommandError"] = "Unknown command action: \(action)"
            }

            writeState(
                terminalPanel: terminalPanel,
                window: window,
                ready: true,
                additionalPayload: payload
            )
            lastHandledCommandID = commandID
        }

        @MainActor
        func evaluate() {
            guard !resolved else { return }
            let currentTabManager = self.tabManager
            let workspace = currentTabManager?.selectedWorkspace ?? currentTabManager?.tabs.first
            let terminalPanel = cmdClickUITestTerminalPanel(in: workspace)
            let mainWindow = terminalPanel?.surface.uiWindow
                ?? currentTabManager.flatMap { self.windowId(for: $0).flatMap { self.mainWindow(for: $0) } }
            if Date() >= deadline {
                let textSnapshot = terminalPanel
                    .flatMap { TerminalController.shared.readTerminalTextForSnapshot(terminalPanel: $0, lineLimit: 200) } ?? ""
                var timeoutPayload: [String: Any] = [:]
                if let currentTabManager {
                    timeoutPayload["tabManager"] = debugManagerToken(currentTabManager)
                    timeoutPayload["workspaceCount"] = currentTabManager.tabs.count
                }
                let waitingFor = [
                    workspace == nil ? "workspace" : nil,
                    terminalPanel == nil ? "terminalPanel" : nil,
                    mainWindow == nil ? "mainWindow" : nil
                ]
                    .compactMap { $0 }
                    .joined(separator: ",")
                if !waitingFor.isEmpty {
                    timeoutPayload["waitingFor"] = waitingFor
                }
                writeState(
                    terminalPanel: terminalPanel,
                    window: mainWindow,
                    ready: false,
                    setupError: "Timed out waiting for terminal cmd-click setup. text=\(textSnapshot)",
                    additionalPayload: timeoutPayload
                )
                resolved = true
                cleanup()
                return
            }

            if currentTabManager == nil {
                writeTerminalCmdClickUITestData(at: manifestPath, updates: [
                    "ready": "0",
                    "setupError": "Waiting for tab manager"
                ])
                return
            }

            guard let workspace,
                  let terminalPanel,
                  let mainWindow else {
                var waitingPayload: [String: Any] = [
                    "ready": "0",
                    "setupError": "Waiting for terminal workspace"
                ]
                if let currentTabManager {
                    waitingPayload["tabManager"] = debugManagerToken(currentTabManager)
                    waitingPayload["workspaceCount"] = currentTabManager.tabs.count
                }
                let waitingFor = [
                    workspace == nil ? "workspace" : nil,
                    terminalPanel == nil ? "terminalPanel" : nil,
                    mainWindow == nil ? "mainWindow" : nil
                ]
                    .compactMap { $0 }
                    .joined(separator: ",")
                if !waitingFor.isEmpty {
                    waitingPayload["waitingFor"] = waitingFor
                }
                writeTerminalCmdClickUITestData(at: manifestPath, updates: waitingPayload)
                return
            }

            resizeWindowIfNeeded(mainWindow)
            mainWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            terminalPanel.focus()

            do {
                try FileManager.default.createDirectory(
                    at: fixtureDirectoryURL,
                    withIntermediateDirectories: true
                )
                try FileManager.default.createDirectory(
                    at: expectedFileURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                if !skipFixtureFile, !FileManager.default.fileExists(atPath: expectedFileURL.path) {
                    try "fixture\n".write(to: expectedFileURL, atomically: true, encoding: .utf8)
                }
                if !FileManager.default.fileExists(atPath: siblingFileURL.path) {
                    try "fixture\n".write(to: siblingFileURL, atomically: true, encoding: .utf8)
                }
                for extraFileName in extraFileNames where !extraFileName.isEmpty {
                    let extraFileURL = fixtureDirectoryURL.appendingPathComponent(extraFileName)
                    try FileManager.default.createDirectory(
                        at: extraFileURL.deletingLastPathComponent(),
                        withIntermediateDirectories: true
                    )
                    if !FileManager.default.fileExists(atPath: extraFileURL.path) {
                        try "fixture\n".write(to: extraFileURL, atomically: true, encoding: .utf8)
                    }
                }
            } catch {
                writeState(
                    terminalPanel: terminalPanel,
                    window: mainWindow,
                    ready: false,
                    setupError: "Failed to create fixture: \(error.localizedDescription)"
                )
                resolved = true
                cleanup()
                return
            }

            workspace.updatePanelDirectory(panelId: terminalPanel.id, directory: fixtureDirectoryURL.path)

            let terminalFrame = terminalPanel.hostedView.debugPortalFrameInWindow
            let terminalReady = terminalPanel.surface.surface != nil
            let terminalVisible = terminalPanel.surface.isViewInWindow &&
                terminalPanel.hostedView.debugPortalVisibleInUI &&
                !terminalFrame.isEmpty &&
                terminalFrame.width > 0 &&
                terminalFrame.height > 0

            if terminalReady && terminalVisible && !seeded {
                seeded = true
                sendTextWhenReady(shellCommand, to: workspace, beforeSend: {
                    workspace.updatePanelDirectory(panelId: terminalPanel.id, directory: fixtureDirectoryURL.path)
                })
            }

            let visibleText = TerminalController.shared.readTerminalTextForSnapshot(
                terminalPanel: terminalPanel,
                lineLimit: 200
            ) ?? ""
            let renderedTokenCount = max(0, visibleText.components(separatedBy: displayToken).count - 1)
            let hasRenderedToken = renderedTokenCount >= 6
            if hasRenderedToken,
               (tokenPointPayload?["tokenLayoutMatch"] as? String) != "1" {
                tokenPointPayload = tokenPoints(in: terminalPanel, visibleText: visibleText)
            }
            let tokenLayoutReady = (tokenPointPayload?["tokenLayoutMatch"] as? String) == "1"

            writeState(
                terminalPanel: terminalPanel,
                window: mainWindow,
                ready: terminalReady && terminalVisible && hasRenderedToken && tokenLayoutReady,
                additionalPayload: [
                    "seeded": seeded ? "1" : "0",
                    "hasRenderedToken": hasRenderedToken ? "1" : "0",
                    "renderedTokenCount": renderedTokenCount,
                    "visibleTextTail": String(visibleText.suffix(1200))
                ]
            )

            guard terminalReady, terminalVisible, hasRenderedToken, tokenLayoutReady else { return }
            if commandPath?.isEmpty == false {
                executePendingCommandIfNeeded(
                    workspace: workspace,
                    terminalPanel: terminalPanel,
                    window: mainWindow
                )
                return
            }
            resolved = true
            cleanup()
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceHostedViewDidMoveToWindow,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        let poller = DispatchSource.makeTimerSource(queue: .main)
        poller.schedule(deadline: .now(), repeating: .milliseconds(100))
        poller.setEventHandler {
            Task { @MainActor in evaluate() }
        }
        terminalCmdClickUITestPoller = poller
        cmuxDebugLog("cmdclick.ui.setup poller_started manifest=\(manifestPath)")
        poller.resume()
    }

    private func writeTerminalCmdClickUITestData(at path: String, updates: [String: Any]) {
        let url = URL(fileURLWithPath: path)
        var payload: [String: Any] = [:]
        if let data = try? Data(contentsOf: url),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            payload = object
        }
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) else {
            cmuxDebugLog("cmdclick.ui.write skip reason=json path=\(path)")
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: url, options: .atomic)
        } catch {
            cmuxDebugLog("cmdclick.ui.write error path=\(path) error=\(error.localizedDescription)")
        }
    }

    private func setupDisplayResolutionUITestDiagnosticsIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_DISPLAY_RENDER_STATS"] == "1" else { return }
        guard !didSetupDisplayResolutionUITestDiagnostics else { return }
        didSetupDisplayResolutionUITestDiagnostics = true

        let center = NotificationCenter.default
        let observe: (Notification.Name, String) -> Void = { [weak self] name, stage in
            guard let self else { return }
            let observer = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.uiTestDiagnosticsWriter.write(stage: stage)
                }
            }
            self.displayResolutionUITestObservers.append(observer)
        }

        observe(NSWindow.didResizeNotification, "displayUITest.windowDidResize")
        observe(NSWindow.didMoveNotification, "displayUITest.windowDidMove")
        observe(NSWindow.didChangeScreenNotification, "displayUITest.windowDidChangeScreen")
        observe(NSWindow.didChangeBackingPropertiesNotification, "displayUITest.windowDidChangeBacking")
        observe(.terminalSurfaceDidBecomeReady, "displayUITest.terminalSurfaceDidBecomeReady")
        observe(.terminalPortalVisibilityDidChange, "displayUITest.terminalPortalVisibilityDidChange")

        uiTestDiagnosticsWriter.write(stage: "displayUITest.setup")
    }

    private func setupPortalStatsUITestDiagnosticsIfNeeded() {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_PORTAL_STATS"] == "1" else { return }
        guard !didSetupPortalStatsUITestDiagnostics else { return }
        didSetupPortalStatsUITestDiagnostics = true

        let observer = NotificationCenter.default.addObserver(
            forName: .terminalPortalVisibilityDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.uiTestDiagnosticsWriter.write(stage: "feedSidebarUITest.terminalPortalVisibilityDidChange")
            }
        }
        portalStatsUITestObservers.append(observer)
        uiTestDiagnosticsWriter.write(stage: "feedSidebarUITest.portalStats.setup")
    }

#endif

    private func captureSessionLaunchStateIfNeeded(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        guard !didCaptureSessionLaunchState else { return }
        didCaptureSessionLaunchState = true
        // Test processes must not leave a production lifecycle sentinel behind;
        // this also keeps isolated unit-test app delegates from affecting the
        // user's next launch.
        guard !isRunningUnderXCTest(environment), !isRunningUnderXCTestCached else { return }
        previousSessionLaunchStartedAt = GhosttyCrashBreadcrumb.priorSessionLaunchStartDate(environment: environment)
        previousSessionLaunchWasUnclean = GhosttyCrashBreadcrumb.captureSessionLaunchState(
            environment: environment
        )
        didArmSessionLaunchSentinel = true
#if DEBUG
        cmuxDebugLog(
            "session.launchState previousUnclean=\(previousSessionLaunchWasUnclean ? 1 : 0)"
        )
#endif
    }

    private func prepareStartupSessionSnapshotIfNeeded() {
        guard !didPrepareStartupSessionSnapshot else { return }
        didPrepareStartupSessionSnapshot = true
        Self.removeLegacyPersistedWindowGeometry()

        let environment = ProcessInfo.processInfo.environment
        if !isRunningUnderXCTest(environment), !isRunningUnderXCTestCached {
            Task.detached(priority: .utility) {
                SessionScrollbackReplayStore.sweepStaleReplayFiles(
                    olderThan: Date().addingTimeInterval(
                        -SessionScrollbackReplayStore.staleReplayLifetime
                    )
                )
            }
        }

        if shouldAwaitCrashRecoveryProbe() {
            isWaitingForStartupCrashRecoveryProbe = true
            let pendingCrashScanTask = pendingCrashScanTaskIfNeeded()
            Task { @MainActor [weak self] in
                let pendingCrash = await pendingCrashScanTask.value
                guard let self, !Task.isCancelled, !self.isTerminatingApp else { return }
                if pendingCrash != nil {
                    self.previousSessionLaunchWasUnclean = true
                }
#if DEBUG
                cmuxDebugLog(
                    "session.restore.crashProbe pending=\(pendingCrash != nil ? 1 : 0)"
                )
#endif
                self.isWaitingForStartupCrashRecoveryProbe = false
                self.finishPreparingStartupSessionSnapshot()
                self.resumeDeferredInitialMainWindowBootstrapIfNeeded()
            }
            return
        }
        finishPreparingStartupSessionSnapshot()
    }

    /// A missing primary with a backup is ambiguous until the asynchronous
    /// crash-artifact probe completes. Replay-file cleanup runs independently
    /// in a detached utility task and does not participate in this restore gate.
    private func shouldAwaitCrashRecoveryProbe() -> Bool {
        guard SessionRestorePolicy.shouldAttemptRestore(),
              !didHandleExplicitOpenIntentAtStartup,
              !isRunningUnderXCTest(ProcessInfo.processInfo.environment),
              !previousSessionLaunchWasUnclean,
              !Self.hasCrashOnlyPrimarySnapshotRemovalMarker(),
              let primaryURL = sessionSnapshotStore.defaultSnapshotFileURL(),
              let backupURL = sessionSnapshotStore.manualRestoreSnapshotFileURL() else {
            return false
        }
        return !FileManager.default.fileExists(atPath: primaryURL.path)
            && FileManager.default.fileExists(atPath: backupURL.path)
    }

    private func finishPreparingStartupSessionSnapshot() {
        // Decode the primary once: the archive, the `-previous` sync, and the
        // restore below all read it, and none of them rewrites it.
        let primaryOutcome = sessionSnapshotStore.defaultSnapshotFileURL().map {
            sessionSnapshotStore.loadOutcome(fileURL: $0)
        }
        installSessionSnapshotOverwriteGuardIfNeeded(primaryOutcome: primaryOutcome)
        syncManualRestoreSnapshotCachePruningCrashDiagnostics(
            preserveExistingBackup: previousSessionLaunchWasUnclean,
            primaryOutcome: primaryOutcome
        )
        let sanitizedStartupSnapshot = loadStartupSessionSnapshotPruningCrashDiagnostics(
            primaryOutcome: primaryOutcome
        )
        // Before the restore guard, so a skipped restore still drops stale checkpoints.
        prepareSessionScrollbackCheckpointsForLaunch(previousLaunchWasUnclean: previousSessionLaunchWasUnclean)
        guard SessionRestorePolicy.shouldAttemptRestore(),
              !didHandleExplicitOpenIntentAtStartup else { return }
        // After a crash the primary snapshot comes from the 8 s autosave, which
        // never carries scrollback; recover it from the latest checkpoints. A
        // clean exit already wrote scrollback and discarded them above.
        if previousSessionLaunchWasUnclean,
           let sanitizedStartupSnapshot,
           let checkpointStore = sessionScrollbackCheckpointStore() {
            startupSessionSnapshot = checkpointStore.merging(into: sanitizedStartupSnapshot)
        } else {
            startupSessionSnapshot = sanitizedStartupSnapshot
        }
    }

    /// Archives the on-disk snapshot and installs the overwrite guard once per
    /// process, before the first `-previous` sync or primary write. Skipped
    /// under XCTest so tests never archive into real Application Support.
    func installSessionSnapshotOverwriteGuardIfNeeded(
        primaryOutcome: SessionSnapshotLoadOutcome<AppSessionSnapshot>? = nil
    ) {
        guard sessionSnapshotOverwriteGuard == nil,
              !isRunningUnderXCTest(ProcessInfo.processInfo.environment),
              !isRunningUnderXCTestCached else { return }
        archiveSessionSnapshotAndInstallOverwriteGuard(
            primaryOutcome: primaryOutcome,
            recoversMissingPrimary: Self.shouldRecoverMissingPrimarySessionSnapshot(
                previousLaunchWasUnclean: previousSessionLaunchWasUnclean,
                crashOnlyPrimarySnapshotRemovalMarker: Self.hasCrashOnlyPrimarySnapshotRemovalMarker()
            )
        )
    }

    private func resumeDeferredInitialMainWindowBootstrapIfNeeded() {
        guard !didHandleExplicitOpenIntentAtStartup,
              let debugSource = deferredInitialMainWindowBootstrapDebugSource else {
            deferredInitialMainWindowBootstrapDebugSource = nil
            return
        }
        deferredInitialMainWindowBootstrapDebugSource = nil
        scheduleInitialMainWindowBootstrap(debugSource: debugSource)
    }

    private func loadStartupSessionSnapshotPruningCrashDiagnostics(
        primaryOutcome: SessionSnapshotLoadOutcome<AppSessionSnapshot>? = nil
    ) -> AppSessionSnapshot? {
        guard let primaryURL = sessionSnapshotStore.defaultSnapshotFileURL() else { return nil }
        switch primaryOutcome ?? sessionSnapshotStore.loadOutcome(fileURL: primaryURL) {
        case .loaded(let snapshot):
            if let prunedSnapshot = SessionPersistencePolicy
                .pruningCmuxCrashDiagnosticWindows(from: snapshot)
                .snapshot {
                return prunedSnapshot
            }
            return loadManualRestoreSessionSnapshotPruningCrashDiagnostics()
        case .missing:
            if Self.shouldRecoverMissingPrimarySessionSnapshot(
                previousLaunchWasUnclean: previousSessionLaunchWasUnclean,
                crashOnlyPrimarySnapshotRemovalMarker: Self.hasCrashOnlyPrimarySnapshotRemovalMarker()
            ) {
                return loadManualRestoreSessionSnapshotPruningCrashDiagnostics()
            }
            return nil
        case .unusable:
            // Session data exists but cannot be restored: never start empty
            // while the backup or an archived launch can still be restored.
            if let backup = loadManualRestoreSessionSnapshotPruningCrashDiagnostics() {
                return backup
            }
            guard let recovered = sessionSnapshotStore.newestRestorableHistorySnapshot({
                SessionPersistencePolicy.pruningCmuxCrashDiagnosticWindows(from: $0).snapshot
            }) else {
                return nil
            }
            // The launch baseline came from files that could not be read;
            // hold poorer saves back against the layout actually restored.
            if let overwriteGuard = sessionSnapshotOverwriteGuard,
               overwriteGuard.baseline < recovered.richness {
                sessionSnapshotOverwriteGuard = SessionSnapshotOverwriteGuard(
                    baseline: recovered.richness,
                    launchDate: overwriteGuard.launchDate
                )
            }
            return recovered
        }
    }

    private func loadManualRestoreSessionSnapshotPruningCrashDiagnostics() -> AppSessionSnapshot? {
        sessionSnapshotStore.loadReopenSessionSnapshot(fileURL: nil).flatMap {
            SessionPersistencePolicy.pruningCmuxCrashDiagnosticWindows(from: $0).snapshot
        }
    }

    private func persistedWindowGeometry(defaults: UserDefaults = .standard) -> PersistedWindowGeometry? {
        Self.removeLegacyPersistedWindowGeometry(defaults: defaults)
        guard let data = defaults.data(forKey: Self.persistedWindowGeometryDefaultsKey) else {
            return nil
        }
        guard let payload = Self.decodedPersistedWindowGeometryData(data) else {
            defaults.removeObject(forKey: Self.persistedWindowGeometryDefaultsKey)
            return nil
        }
        return payload
    }

    private func persistWindowGeometry(
        frame: SessionRectSnapshot?,
        display: SessionDisplaySnapshot?,
        defaults: UserDefaults = .standard
    ) {
        Self.removeLegacyPersistedWindowGeometry(defaults: defaults)
        guard let data = Self.encodedPersistedWindowGeometryData(frame: frame, display: display) else {
            return
        }
        defaults.setIfChanged(data, forKey: Self.persistedWindowGeometryDefaultsKey)
    }

    private nonisolated static func encodedPersistedWindowGeometryData(
        frame: SessionRectSnapshot?,
        display: SessionDisplaySnapshot?
    ) -> Data? {
        guard let frame else { return nil }
        let payload = PersistedWindowGeometry(
            version: persistedWindowGeometrySchemaVersion,
            frame: frame,
            display: display
        )
        // Sorted keys keep the bytes stable so autosave can skip unchanged writes.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(payload)
    }

    nonisolated static func decodedPersistedWindowGeometryData(_ data: Data) -> PersistedWindowGeometry? {
        guard let payload = try? JSONDecoder().decode(PersistedWindowGeometry.self, from: data),
              payload.version == persistedWindowGeometrySchemaVersion else {
            return nil
        }
        return payload
    }

    private nonisolated static func removeLegacyPersistedWindowGeometry(
        defaults: UserDefaults = .standard
    ) {
        SessionSnapshotPersistenceWriter.removeLegacyPersistedWindowGeometry(defaults: defaults)
    }

    private func persistWindowGeometry(from window: NSWindow?) {
        guard let window else { return }
        persistWindowGeometry(
            frame: SessionRectSnapshot(window.frame),
            display: displaySnapshot(for: window)
        )
    }

    func currentDisplayGeometries() -> (available: [SessionDisplayGeometry], fallback: SessionDisplayGeometry?) {
        let available = NSScreen.screens.map { screen in
            SessionDisplayGeometry(
                displayID: screen.cmuxDisplayID,
                stableID: screen.cmuxStableDisplayKey,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
        }
        let fallback = (NSScreen.main ?? NSScreen.screens.first).map { screen in
            SessionDisplayGeometry(
                displayID: screen.cmuxDisplayID,
                stableID: screen.cmuxStableDisplayKey,
                frame: screen.frame,
                visibleFrame: screen.visibleFrame
            )
        }
        return (available, fallback)
    }

    private func resolvedPersistedWindowGeometryFrame() -> NSRect? {
        let displays = currentDisplayGeometries()
        let fallbackGeometry = persistedWindowGeometry()
        return Self.resolvedWindowFrame(
            from: fallbackGeometry?.frame,
            display: fallbackGeometry?.display,
            availableDisplays: displays.available,
            fallbackDisplay: displays.fallback
        )
    }

    private func attemptStartupSessionRestoreAndSaveIfNeeded(primaryWindow: NSWindow) {
        let didApplyStartupSessionRestore = attemptStartupSessionRestoreIfNeeded(
            primaryWindow: primaryWindow
        )
        if !didApplyStartupSessionRestore, didAttemptStartupSessionRestore {
            // No snapshot restore ran (fresh start / restore disabled):
            // replay the agent journal now. When a restore DID run,
            // completeSessionRestoreOperation triggers replay after the
            // restored panel-identity aliases are recorded.
            AgentJournalLifecycleCenter.shared.noteStartupReplayReady()
            scheduleAgentSessionRecoveryAfterUncleanLaunchIfNeeded()
        }
        if Self.shouldSaveSessionSnapshotAfterMainWindowRegistration(
            isTerminatingApp: isTerminatingApp,
            didApplyStartupSessionRestore: didApplyStartupSessionRestore,
            isApplyingSessionRestore: isApplyingSessionRestore,
            isStartupSessionRestorePending: !didAttemptStartupSessionRestore
        ) {
            saveSessionSnapshotAfterLoadingProcessDetectedIndexes(includeScrollback: false)
        }
    }

    @discardableResult
    private func attemptStartupSessionRestoreIfNeeded(primaryWindow: NSWindow) -> Bool {
        guard !didAttemptStartupSessionRestore else { return false }
        guard SurfaceResumeApprovalStore.signingSecretIsReady else {
            SurfaceResumeApprovalStore.whenSigningSecretReady { [weak self, weak primaryWindow] in
                DispatchQueue.main.async {
                    guard let self, let primaryWindow else { return }
                    self.attemptStartupSessionRestoreAndSaveIfNeeded(primaryWindow: primaryWindow)
                }
            }
            return false
        }
        didAttemptStartupSessionRestore = true
        // Flush deferred navigation links unless additional restored windows remain pending.
        defer {
            if !isApplyingSessionRestore {
                flushPendingStartupNavigationURLRequests()
            }
        }
        guard !didHandleExplicitOpenIntentAtStartup else { return false }
        guard let primaryContext = contextForMainTerminalWindow(primaryWindow) else { return false }

        let startupSnapshot = startupSessionSnapshot
        primaryContext.tabManager.prepareLegacyWorkspaceCustomizationMigration(
            afterRestoring: startupSnapshot?.windows.flatMap(\.tabManager.workspaces) ?? []
        )
        let primaryWindowSnapshot = startupSnapshot?.windows.first
        if let primaryWindowSnapshot {
            if !isApplyingSessionRestore {
                SurfaceResumeRunPromptBatch.shared.beginRestorePass()
            }
            isApplyingSessionRestore = true
#if DEBUG
            cmuxDebugLog(
                "session.restore.start windows=\(startupSnapshot?.windows.count ?? 0) " +
                    "primaryFrame={\(sessionRectLogDescription(primaryWindowSnapshot.frame))} " +
                    "primaryDisplay={\(debugSessionDisplayDescription(primaryWindowSnapshot.display))}"
            )
#endif
            applySessionWindowSnapshot(
                primaryWindowSnapshot,
                to: primaryContext,
                window: primaryWindow
            )
        } else {
            let displays = currentDisplayGeometries()
            let fallbackGeometry = persistedWindowGeometry()
            if let restoredFrame = Self.resolvedStartupPrimaryWindowFrame(
                primarySnapshot: nil,
                fallbackFrame: fallbackGeometry?.frame,
                fallbackDisplaySnapshot: fallbackGeometry?.display,
                availableDisplays: displays.available,
                fallbackDisplay: displays.fallback
            ) {
                primaryWindow.setFrame(restoredFrame, display: true)
            }
        }

        guard let startupSnapshot else { return false }

        let additionalWindows = Array(startupSnapshot
            .windows
            .dropFirst()
            .prefix(max(0, SessionPersistencePolicy.maxWindowsPerSnapshot - 1)))
#if DEBUG
        for (index, windowSnapshot) in additionalWindows.enumerated() {
            cmuxDebugLog(
                "session.restore.enqueueAdditional idx=\(index + 1) " +
                    "frame={\(sessionRectLogDescription(windowSnapshot.frame))} " +
                    "display={\(debugSessionDisplayDescription(windowSnapshot.display))}"
            )
        }
#endif
        if !additionalWindows.isEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                var excludedStableIdentities = self.liveStableIdentitySet()
                var excludedWorkspaceIds = self.liveWorkspaceIdSet()
                for windowSnapshot in additionalWindows {
                    let windowId = self.createMainWindow(
                        sessionWindowSnapshot: windowSnapshot,
                        excludingStableIdentitiesFromSessionSnapshot: excludedStableIdentities,
                        excludingWorkspaceIdsFromSessionSnapshot: excludedWorkspaceIds
                    )
                    if let context = self.mainWindowContexts.values.first(where: { $0.windowId == windowId }) {
                        excludedStableIdentities.formUnion(context.tabManager.liveStableIdentitySet())
                        excludedWorkspaceIds.formUnion(context.tabManager.liveWorkspaceIdSet())
                    }
                }
                self.completeSessionRestoreOperation(isManualReopen: false)
            }
        } else {
            completeSessionRestoreOperation(isManualReopen: false)
        }
        return true
    }

    private func completeSessionRestoreOperation(isManualReopen: Bool) {
        // Every restored workspace has enqueued its identity aliases by now;
        // the journal consumer is FIFO, so the replay fold sees all of them.
        AgentJournalLifecycleCenter.shared.noteStartupReplayReady()
        if !isManualReopen {
            scheduleAgentSessionRecoveryAfterUncleanLaunchIfNeeded()
        }
        startupSessionSnapshot = nil
        let wasApplyingSessionRestore = isApplyingSessionRestore
        isApplyingSessionRestore = false
        if wasApplyingSessionRestore {
            SurfaceResumeRunPromptBatch.shared.endRestorePass()
            NotificationCenter.default.post(name: .mainWindowContextsDidChange, object: self)
        }
        if isScreenChangeCaptureSuppressed {
            // A display change arrived mid-restore and its reconcile pass was
            // skipped. Queue it now that restore is done
            // so remembered frames for the new configuration are applied and
            // `lastAppliedConfigurationSignature` catches up.
            scheduleScreenChangeReconcileWhenIdle()
        }
        flushPendingStartupNavigationURLRequests()
        // After a crash restore, the recovered scrollback lives only in memory
        // under the restored panel ids; write it back as checkpoints so a second
        // crash keeps it. A clean launch or manual reopen restored from a
        // scrollback-bearing save, so the next checkpoint suffices there.
        if !isManualReopen, previousSessionLaunchWasUnclean {
            sessionScrollbackCheckpointCoordinator?.seed(sessionScrollbackCheckpointRestoredSeeds())
        }
        if Self.shouldSaveSessionSnapshotOnRestoreCompletion(isManualReopen: isManualReopen) {
            // Auto-resume input can be queued before tmux has spawned; preserve
            // restored process-detected bindings until a later live scan.
            _ = saveSessionSnapshot(includeScrollback: false)
        }
    }

    private func consumeWindowlessRecoverableRouteForSessionReopen(windowId: UUID) {
        guard let route = mainWindowLifecycleCoordinator.orphanedRoute(windowId: windowId),
              route.window == nil else {
            return
        }
        retireWindowlessRecoverableMainWindowRoute(route)
    }

    @discardableResult
    func reopenPreviousSession(shouldActivate: Bool = true) -> Bool {
        guard let snapshot = sessionSnapshotStore.loadReopenSessionSnapshot(fileURL: nil) else {
            return false
        }
        return restorePreviousSessionSnapshot(snapshot, shouldActivate: shouldActivate)
    }

    @discardableResult
    func restorePreviousSessionSnapshot(
        _ snapshot: AppSessionSnapshot,
        shouldActivate: Bool = true
    ) -> Bool {
        guard let snapshot = SessionPersistencePolicy.pruningCmuxCrashDiagnosticWindows(from: snapshot).snapshot else {
            return false
        }
        let snapshotWindows = Array(
            snapshot.windows.prefix(SessionPersistencePolicy.maxWindowsPerSnapshot)
        )
        guard !snapshotWindows.isEmpty else { return false }

        (tabManager ?? mainWindowContexts.values.first?.tabManager)?
            .prepareLegacyWorkspaceCustomizationMigration(
                afterRestoring: snapshotWindows.flatMap(\.tabManager.workspaces)
            )
        if !isApplyingSessionRestore {
            SurfaceResumeRunPromptBatch.shared.beginRestorePass()
        }
        isApplyingSessionRestore = true
        startupSessionSnapshot = nil
        didAttemptStartupSessionRestore = true
        for windowSnapshot in snapshotWindows {
            guard let windowId = windowSnapshot.windowId else { continue }
            consumeWindowlessRecoverableRouteForSessionReopen(windowId: windowId)
        }
        var createdWindowIds: [UUID] = []
        var excludedWorkspaceIds = liveWorkspaceIdSet()

        for windowSnapshot in snapshotWindows {
            let windowId = createMainWindow(
                sessionWindowSnapshot: windowSnapshot,
                shouldActivate: false,
                excludingStableIdentitiesFromSessionSnapshot: liveStableIdentitySet(),
                excludingWorkspaceIdsFromSessionSnapshot: excludedWorkspaceIds
            )
            createdWindowIds.append(windowId)
            if let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }) {
                excludedWorkspaceIds.formUnion(context.tabManager.liveWorkspaceIdSet())
            }
        }

        completeSessionRestoreOperation(isManualReopen: true)

        if shouldActivate,
           let primaryWindowId = createdWindowIds.first,
           let primaryWindow = mainWindow(for: primaryWindowId) {
            primaryWindow.makeKeyAndOrderFront(nil)
            setActiveMainWindow(primaryWindow)
            NSRunningApplication.current.activate(
                options: [.activateAllWindows, .activateIgnoringOtherApps]
            )
        }

        return true
    }

    private func applySessionWindowSnapshot(
        _ snapshot: SessionWindowSnapshot,
        to context: MainWindowContext,
        window: NSWindow?
    ) {
#if DEBUG
        cmuxDebugLog(
            "session.restore.apply window=\(context.windowId.uuidString.prefix(8)) " +
                "liveWin=\(window?.windowNumber ?? -1) " +
                "snapshotFrame={\(sessionRectLogDescription(snapshot.frame))} " +
                "snapshotDisplay={\(debugSessionDisplayDescription(snapshot.display))}"
        )
#endif
        context.tabManager.restoreSessionSnapshot(
            snapshot.tabManager,
            deferBrowserPanels: true,
            workspaceCreateIdempotencyCache: TerminalController.shared.workspaceCreateIdempotencyCache
        )
        // A snapshot saved with Chief on carries its Home; with Chief off, drop it.
        ChiefHomeNavigation.removeHome(in: context.tabManager)
        context.restoreWindowDockSessionSnapshot(
            snapshot,
            notificationStore: notificationStore,
            deferBrowserPanels: true
        )
        // Seed restored per-config frames for later configuration switches.
        if let configFrames = snapshot.configFrames {
            windowConfigFrames[context.windowId] = SessionConfigFrameRing(entries: configFrames)
        }
        if let originalWindowId = snapshot.windowId,
           originalWindowId != context.windowId {
            ClosedItemHistoryStore.shared.remapWorkspaceWindowIds(from: originalWindowId, to: context.windowId)
            ClosedItemHistoryStore.shared.flushPendingSaves()
        }
        context.sidebarState.setVisible(snapshot.sidebar.isVisible)
        context.sidebarState.persistedWidth = CGFloat(
            SessionPersistencePolicy.sanitizedSidebarWidth(snapshot.sidebar.width)
        )
        context.sidebarSelectionState.selection = snapshot.sidebar.selection.sidebarSelection

        if let restoredFrame = resolvedWindowFrame(from: snapshot), let window {
            window.setFrame(restoredFrame, display: true)
#if DEBUG
            cmuxDebugLog(
                "session.restore.frameApplied window=\(context.windowId.uuidString.prefix(8)) " +
                    "applied={\(nsRectLogDescription(window.frame))}"
            )
#endif
        }
    }

    private func resolvedWindowFrame(from snapshot: SessionWindowSnapshot?) -> NSRect? {
        let displays = currentDisplayGeometries()
        return Self.resolvedWindowFrame(
            from: snapshot,
            currentSignature: displays.available
                .displayConfigurationSignature(isMirrored: Self.displaysAreMirrored()),
            availableDisplays: displays.available,
            fallbackDisplay: displays.fallback
        )
    }

    nonisolated static func resolvedStartupPrimaryWindowFrame(
        primarySnapshot: SessionWindowSnapshot?,
        fallbackFrame: SessionRectSnapshot?,
        fallbackDisplaySnapshot: SessionDisplaySnapshot?,
        availableDisplays: [SessionDisplayGeometry],
        fallbackDisplay: SessionDisplayGeometry?,
        isMirrored: Bool = false
    ) -> CGRect? {
        if let primary = resolvedWindowFrame(
            from: primarySnapshot,
            currentSignature: availableDisplays.displayConfigurationSignature(isMirrored: isMirrored),
            availableDisplays: availableDisplays,
            fallbackDisplay: fallbackDisplay
        ) {
            return primary
        }

        return resolvedWindowFrame(
            from: fallbackFrame,
            display: fallbackDisplaySnapshot,
            availableDisplays: availableDisplays,
            fallbackDisplay: fallbackDisplay
        )
    }

    nonisolated static func resolvedWindowFrame(
        from frameSnapshot: SessionRectSnapshot?,
        display displaySnapshot: SessionDisplaySnapshot?,
        availableDisplays: [SessionDisplayGeometry],
        fallbackDisplay: SessionDisplayGeometry?
    ) -> CGRect? {
        guard let frameSnapshot else { return nil }
        let frame = frameSnapshot.cgRect
        guard frame.width.isFinite,
              frame.height.isFinite,
              frame.origin.x.isFinite,
              frame.origin.y.isFinite else {
            return nil
        }

        let minWidth = CGFloat(SessionPersistencePolicy.minimumWindowWidth)
        let minHeight = CGFloat(SessionPersistencePolicy.minimumWindowHeight)
        guard frame.width >= minWidth,
              frame.height >= minHeight else {
            return nil
        }

        guard !availableDisplays.isEmpty else { return frame }

        let resolvedFrame: CGRect
        if let targetDisplay = display(for: displaySnapshot, in: availableDisplays) {
            if canReuseSavedDisplayCoordinates(
                frame: frame,
                displaySnapshot: displaySnapshot,
                targetDisplay: targetDisplay
            ) {
                resolvedFrame = frame
            } else {
                resolvedFrame = resolvedWindowFrame(
                    frame: frame,
                    displaySnapshot: displaySnapshot,
                    targetDisplay: targetDisplay,
                    minWidth: minWidth,
                    minHeight: minHeight
                )
            }
        } else if availableDisplays.contains(where: { $0.visibleFrame.intersects(frame) }) {
            resolvedFrame = frame
        } else if let fallbackDisplay,
                  let sourceReference = displaySnapshot?.visibleFrame?.cgRect ?? displaySnapshot?.frame?.cgRect {
            resolvedFrame = remappedFrame(
                frame,
                from: sourceReference,
                to: fallbackDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        } else if let fallbackDisplay,
                  !availableDisplays.contains(where: { $0.visibleFrame.intersects(frame) }) {
            resolvedFrame = centeredFrame(
                frame,
                in: fallbackDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        } else {
            resolvedFrame = frame
        }

        // Display identity and overlap with current displays decide whether the
        // saved coordinates can be reused or must first be remapped. Visibility
        // is a separate invariant: every restored candidate passes through the
        // same fit core used after live display-topology changes.
        return MainWindowVisibleFrameFitCore().fittedFrame(
            for: resolvedFrame,
            displays: availableDisplays,
            minimumWidth: minWidth,
            minimumHeight: minHeight
        ) ?? resolvedFrame
    }

    private nonisolated static func resolvedWindowFrame(
        frame: CGRect,
        displaySnapshot: SessionDisplaySnapshot?,
        targetDisplay: SessionDisplayGeometry,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        if targetDisplay.visibleFrame.intersects(frame) {
            return frame
        }

        if let sourceReference = displaySnapshot?.visibleFrame?.cgRect ?? displaySnapshot?.frame?.cgRect {
            return remappedFrame(
                frame,
                from: sourceReference,
                to: targetDisplay.visibleFrame,
                minWidth: minWidth,
                minHeight: minHeight
            )
        }

        return centeredFrame(
            frame,
            in: targetDisplay.visibleFrame,
            minWidth: minWidth,
            minHeight: minHeight
        )
    }

    private nonisolated static func display(
        for snapshot: SessionDisplaySnapshot?,
        in displays: [SessionDisplayGeometry]
    ) -> SessionDisplayGeometry? {
        guard let snapshot else { return nil }
        if let stableID = snapshot.stableID, !stableID.isEmpty {
            let matches = displays.filter { $0.stableID == stableID }
            if matches.count == 1 { return matches[0] }
            if let geometryMatch = displayMatchingSnapshotGeometry(for: snapshot, in: matches) {
                return geometryMatch
            }
            let unidentifiedDisplays = displays.filter { ($0.stableID ?? "").isEmpty }
            return displayMatchingSnapshotGeometry(for: snapshot, in: unidentifiedDisplays)
        }
        if let displayID = snapshot.displayID,
           let exact = displays.first(where: { $0.displayID == displayID }) {
            return exact
        }
        return displayMatchingSnapshotGeometry(for: snapshot, in: displays)
    }

    private nonisolated static func remappedFrame(
        _ frame: CGRect,
        from sourceRect: CGRect,
        to targetRect: CGRect,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        let source = sourceRect.standardized
        let target = targetRect.standardized
        guard source.width.isFinite,
              source.height.isFinite,
              source.width > 1,
              source.height > 1,
              target.width.isFinite,
              target.height.isFinite,
              target.width > 0,
              target.height > 0 else {
            return centeredFrame(frame, in: targetRect, minWidth: minWidth, minHeight: minHeight)
        }

        let relativeX = (frame.minX - source.minX) / source.width
        let relativeY = (frame.minY - source.minY) / source.height
        let relativeWidth = frame.width / source.width
        let relativeHeight = frame.height / source.height

        let remapped = CGRect(
            x: target.minX + (relativeX * target.width),
            y: target.minY + (relativeY * target.height),
            width: target.width * relativeWidth,
            height: target.height * relativeHeight
        )
        return clampFrame(remapped, within: target, minWidth: minWidth, minHeight: minHeight)
    }

    private nonisolated static func centeredFrame(
        _ frame: CGRect,
        in visibleFrame: CGRect,
        minWidth: CGFloat,
        minHeight: CGFloat
    ) -> CGRect {
        let centered = CGRect(
            x: visibleFrame.midX - (frame.width / 2),
            y: visibleFrame.midY - (frame.height / 2),
            width: frame.width,
            height: frame.height
        )
        return clampFrame(centered, within: visibleFrame, minWidth: minWidth, minHeight: minHeight)
    }

    private nonisolated static func canReuseSavedDisplayCoordinates(
        frame: CGRect,
        displaySnapshot: SessionDisplaySnapshot?,
        targetDisplay: SessionDisplayGeometry
    ) -> Bool {
        guard let displaySnapshot else { return false }
        if let stableID = displaySnapshot.stableID, !stableID.isEmpty {
            guard targetDisplay.stableID == stableID else { return false }
        } else {
            guard let snapshotDisplayID = displaySnapshot.displayID,
                  let targetDisplayID = targetDisplay.displayID,
                  snapshotDisplayID == targetDisplayID else { return false }
        }

        let visibleMatches = displaySnapshot.visibleFrame.map {
            rectApproximatelyEqual($0.cgRect, targetDisplay.visibleFrame)
        } ?? false
        let frameMatches = displaySnapshot.frame.map {
            rectApproximatelyEqual($0.cgRect, targetDisplay.frame)
        } ?? false
        guard visibleMatches || frameMatches else { return false }

        return frame.width.isFinite
            && frame.height.isFinite
            && frame.origin.x.isFinite
            && frame.origin.y.isFinite
    }

    private nonisolated static func rectApproximatelyEqual(
        _ lhs: CGRect,
        _ rhs: CGRect,
        tolerance: CGFloat = 1
    ) -> Bool {
        let lhsStd = lhs.standardized
        let rhsStd = rhs.standardized
        return abs(lhsStd.origin.x - rhsStd.origin.x) <= tolerance
            && abs(lhsStd.origin.y - rhsStd.origin.y) <= tolerance
            && abs(lhsStd.size.width - rhsStd.size.width) <= tolerance
            && abs(lhsStd.size.height - rhsStd.size.height) <= tolerance
    }

    /// Schedule a session snapshot after todo edits settle, through the same
    /// autosave owner that gates timer and typing-debounced saves.
    func saveTodoState(in _: Workspace) {
        sessionAutosaveCoordinator.scheduleTodoStateSave(
            isApplyingSessionRestore: isApplyingSessionRestore
        )
    }

    private func installLifecycleSnapshotObserversIfNeeded() {
        guard !didInstallLifecycleSnapshotObservers else { return }
        didInstallLifecycleSnapshotObservers = true

        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let powerOffObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isTerminatingApp = true
                let ttyDeviceBindings = self.currentSurfaceTTYDeviceBindings()
                let resumeIndexes = await ProcessDetectedResumeIndexes.loadFresh(
                    ttyDeviceBindings: ttyDeviceBindings
                )
                _ = self.saveSessionSnapshot(
                    includeScrollback: true,
                    removeWhenEmpty: false,
                    restorableAgentIndex: resumeIndexes.restorableAgentIndex,
                    surfaceResumeBindingIndex: resumeIndexes.surfaceResumeBindingIndex
                )
                ClosedItemHistoryStore.shared.flushPendingSaves()
            }
        }
        lifecycleSnapshotObservers.append(powerOffObserver)

        let sessionResignObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isTerminatingApp {
                    _ = self.saveSessionSnapshotIncludingProcessDetectedIndexes(includeScrollback: true, removeWhenEmpty: false)
                    ClosedItemHistoryStore.shared.flushPendingSaves()
                } else {
                    self.saveSessionSnapshotAfterLoadingProcessDetectedIndexes(includeScrollback: false)
                }
            }
        }
        lifecycleSnapshotObservers.append(sessionResignObserver)

        let remotePowerObservers = RemoteSessionPowerObserver().install(
            in: workspaceCenter,
            onWillSleep: { [weak self] in self?.prepareRemoteSessionsForSystemSleep() },
            onDidWake: { [weak self] in
                self?.restartSocketListenerIfEnabled(source: "workspace.didWake")
                self?.rearmRemoteSessionsAfterSystemWake()
            }
        )
        lifecycleSnapshotObservers.append(contentsOf: remotePowerObservers)

        registerDisplayReconfigurationCallbackIfNeeded()
        let displayReconfigurationObserver = NotificationCenter.default.addObserver(
            forName: Self.displayReconfigurationNotification,
            object: self,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isBeginning = note.userInfo?["isBeginning"] as? Bool ?? false
                self.handleDisplayReconfiguration(isBeginning: isBeginning)
            }
        }
        lifecycleSnapshotObservers.append(displayReconfigurationObserver)

        let screenReconcileObserver = NotificationCenter.default.addObserver(
            forName: Self.screenChangeReconcileNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.reconcileMainWindowFramesAfterScreenChange()
            }
        }
        lifecycleSnapshotObservers.append(screenReconcileObserver)

        let screenParamsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
#if DEBUG
                let names = NSScreen.screens.map(\.localizedName).joined(separator: ", ")
                cmuxDebugLog(
                    "monitorMemory.screenChange displays=\(NSScreen.screens.count) [\(names)]"
                )
#endif
                self.handleScreenParametersDidChange()
            }
        }
        lifecycleSnapshotObservers.append(screenParamsObserver)
    }

    private func disableSuddenTerminationIfNeeded() {
        guard !didDisableSuddenTermination else { return }
        ProcessInfo.processInfo.disableSuddenTermination()
        didDisableSuddenTermination = true
    }

    private func enableSuddenTerminationIfNeeded() {
        guard didDisableSuddenTermination else { return }
        ProcessInfo.processInfo.enableSuddenTermination()
        didDisableSuddenTermination = false
    }

    func sessionAutosaveFingerprint(
        includeScrollback: Bool,
        restorableAgentIndex: RestorableAgentSessionIndex,
        surfaceResumeBindingIndex: SurfaceResumeBindingIndex
    ) -> Int? {
        guard !includeScrollback else { return nil }

        var hasher = Hasher()
        let routes = orderedSessionRouteSnapshots(
            restorableAgentIndex: restorableAgentIndex,
            surfaceResumeBindingIndex: surfaceResumeBindingIndex,
            freezeWindowlessRoutes: false
        )
        let maximumFingerprintWindows = SessionPersistencePolicy.maxWindowsPerSnapshot
        let currentWindowIds = Set(
            routes.prefix(maximumFingerprintWindows).map(\.windowId)
        )
        let previouslyPersistedWindowIds = Set(
            lastPersistedSessionWindowIds.prefix(maximumFingerprintWindows)
        )
        // Deep work is limited to the windows that can be persisted now plus the
        // bounded set persisted by the previous autosave. A route outside this
        // union cannot affect the next snapshot until topology/order changes.
        let fingerprintCandidateIds = currentWindowIds.union(previouslyPersistedWindowIds)
        let fingerprintCandidates = routes.filter {
            fingerprintCandidateIds.contains($0.windowId)
        }
        let routeProjection = MainWindowRouteAutosaveProjection(
            orderedWindowIds: fingerprintCandidates.map(\.windowId),
            previouslyPersistedWindowIds: lastPersistedSessionWindowIds,
            maximumFingerprintWindows: maximumFingerprintWindows
        )
        // A registered-to-live-orphan transition preserves this lightweight
        // projection, so the lifecycle revision must not force a write for
        // identical session data. Keep it for frozen routes, whose value
        // snapshot is immutable and otherwise has no live fields to fingerprint.
        if routes.contains(where: { route in
            if case .frozen = route { return true }
            return false
        }) {
            hasher.combine(mainWindowLifecycleCoordinator.persistenceTopologyRevision)
        }
        hasher.combine(routes.count)
        hasher.combine(routeProjection.orderedWindowIds.count)

        // Lifecycle topology is cached by the coordinator. Per-route work here
        // stays constant-time; deep workspace/panel fingerprints are reserved
        // for the bounded persisted-window projection below.
        for route in fingerprintCandidates {
            hasher.combine(route.windowId)
            hasher.combine(route.workspaceCount)
            hasher.combine(route.selectedWorkspaceId)
            hasher.combine(route.hasWindowDock)
        }

        let routesByWindowId = Dictionary(
            uniqueKeysWithValues: fingerprintCandidates.map { ($0.windowId, $0) }
        )
        hasher.combine(routeProjection.fingerprintWindowIds.count)
        for windowId in routeProjection.fingerprintWindowIds {
            guard let route = routesByWindowId[windowId] else { continue }
            switch route {
            case .live(let liveRoute):
                hasher.combine(
                    liveRoute.tabManager.sessionAutosaveFingerprint(
                        restorableAgentIndex: restorableAgentIndex,
                        surfaceResumeBindingIndex: surfaceResumeBindingIndex
                    )
                )
                hasher.combine(liveRoute.sidebar.isVisible)
                hasher.combine(
                    Int(
                        SessionPersistencePolicy.sanitizedSidebarWidth(
                            Double(liveRoute.sidebar.persistedWidth)
                        ).rounded()
                    )
                )

                if case .live(let dock)? = liveRoute.dock {
                    hasher.combine(
                        dock.sessionManualUnreadAutosaveFingerprint(
                            notificationStore: notificationStore
                        )
                    )
                }

                switch liveRoute.sidebarSelection.selection {
                case .tabs:
                    hasher.combine(0)
                case .notifications:
                    hasher.combine(1)
                case .home:
                    hasher.combine(2)
                }

                if let window = liveRoute.window {
                    Self.hashFrame(window.frame, into: &hasher)
                } else {
                    hasher.combine(-1)
                }
            case .frozen:
                // Frozen routes are immutable. Their transition increments the
                // coordinator revision, so repeated autosaves need no deep walk.
                hasher.combine("frozen")
            }
        }

        return hasher.finalize()
    }

    @discardableResult
    private func saveSessionSnapshot(
        includeScrollback: Bool,
        removeWhenEmpty: Bool = false,
        preserveManualRestoreBackupOnMissingPrimary: Bool = false,
        restorableAgentIndex: RestorableAgentSessionIndex? = nil,
        surfaceResumeBindingIndex: SurfaceResumeBindingIndex? = nil
    ) -> Bool {
        if Self.shouldSkipSessionSaveDuringStartupTransition(
            isStartupSessionRestorePending: !didAttemptStartupSessionRestore,
            isApplyingSessionRestore: isApplyingSessionRestore,
            includeScrollback: includeScrollback
        ) {
#if DEBUG
            cmuxDebugLog(
                "session.save.skipped reason=startup_restore_transition " +
                    "includeScrollback=\(includeScrollback ? 1 : 0)"
            )
#endif
            return false
        }
        let writeSynchronously = Self.shouldWriteSessionSnapshotSynchronously(
            isTerminatingApp: isTerminatingApp,
            includeScrollback: includeScrollback
        )
        if writeSynchronously {
            TextBoxInputTextView.flushPendingSessionDraftAttachmentCopies()
        }
#if DEBUG
        let timingStart = CmuxTypingTiming.start()
        defer {
            CmuxTypingTiming.logDuration(
                path: "session.saveSnapshot",
                startedAt: timingStart,
                extra: "includeScrollback=\(includeScrollback ? 1 : 0) removeWhenEmpty=\(removeWhenEmpty ? 1 : 0) sync=\(writeSynchronously ? 1 : 0)"
            )
        }
#endif

        let snapshotBuildResult = buildSessionSnapshotResult(
            includeScrollback: includeScrollback,
            restorableAgentIndex: restorableAgentIndex,
            surfaceResumeBindingIndex: surfaceResumeBindingIndex
        )
        guard let snapshot = snapshotBuildResult.snapshot else {
            let preserveManualRestoreBackup =
                preserveManualRestoreBackupOnMissingPrimary ||
                snapshotBuildResult.didRemoveCrashDiagnosticData
            persistSessionSnapshot(
                nil,
                removeWhenEmpty: removeWhenEmpty || snapshotBuildResult.didRemoveCrashDiagnosticData,
                persistedGeometryData: nil,
                synchronously: writeSynchronously,
                preserveManualRestoreBackupOnMissingPrimary: preserveManualRestoreBackup
            )
            return false
        }
        if !includeScrollback {
            lastPersistedSessionWindowIds = snapshot.windows.compactMap(\.windowId)
        }

        let persistedGeometryData = snapshot.windows.first.flatMap { primaryWindow in
            Self.encodedPersistedWindowGeometryData(
                frame: primaryWindow.frame,
                display: primaryWindow.display
            )
        }

#if DEBUG
        debugLogSessionSaveSnapshot(snapshot, includeScrollback: includeScrollback)
#endif
        persistSessionSnapshot(
            snapshot,
            removeWhenEmpty: false,
            persistedGeometryData: persistedGeometryData,
            synchronously: writeSynchronously
        )
        return true
    }

#if DEBUG
    func debugBenchmarkSessionSnapshot(
        includeScrollback: Bool,
        persist: Bool
    ) -> [String: Any] {
        SessionSnapshotDebugBenchmark.run(
            includeScrollback: includeScrollback,
            persist: persist,
            buildSnapshot: { [self] includeScrollback in
                buildSessionSnapshot(includeScrollback: includeScrollback)
            },
            persistedGeometryData: { snapshot in
                snapshot?.windows.first.flatMap { primaryWindow in
                    Self.encodedPersistedWindowGeometryData(
                        frame: primaryWindow.frame,
                        display: primaryWindow.display
                    )
                }
            },
            persistSnapshot: { [self] snapshot, persistedGeometryData in
                persistSessionSnapshot(
                    snapshot,
                    removeWhenEmpty: false,
                    persistedGeometryData: persistedGeometryData,
                    synchronously: true
                )
            }
        )
    }

    func debugBuildSessionSnapshotForTesting(
        includeScrollback: Bool,
        surfaceResumeBindingIndex: SurfaceResumeBindingIndex? = nil
    ) -> AppSessionSnapshot? {
        buildSessionSnapshot(
            includeScrollback: includeScrollback,
            surfaceResumeBindingIndex: surfaceResumeBindingIndex
        )
    }

    func debugSeedSessionSnapshotScrollback(charactersPerTerminal: Int) -> [String: Any] {
        let workspaces = mainWindowRouteSnapshots().flatMap { route in
            route.tabManager.tabs.filter { !$0.isRemoteWorkspace }
        }
        return SessionSnapshotDebugBenchmark.seedScrollback(
            workspaces: workspaces,
            charactersPerTerminal: charactersPerTerminal
        )
    }
#endif

    nonisolated static func shouldPersistSnapshotOnWindowUnregister(isTerminatingApp: Bool) -> Bool {
        !isTerminatingApp
    }

    nonisolated static func shouldSaveSessionSnapshotAfterMainWindowRegistration(
        isTerminatingApp: Bool,
        didApplyStartupSessionRestore: Bool,
        isApplyingSessionRestore: Bool,
        isStartupSessionRestorePending: Bool
    ) -> Bool {
        !isTerminatingApp
            && !didApplyStartupSessionRestore
            && !isApplyingSessionRestore
            && !isStartupSessionRestorePending
    }

    nonisolated static func shouldRunSessionAutosaveTick(
        isTerminatingApp: Bool,
        isStartupSessionRestorePending: Bool
    ) -> Bool {
        SessionAutosaveCoordinator.shouldRunSessionAutosaveTick(
            isTerminatingApp: isTerminatingApp,
            isStartupSessionRestorePending: isStartupSessionRestorePending
        )
    }

    nonisolated static func shouldSaveSessionSnapshotOnApplicationResign(isTerminatingApp _: Bool) -> Bool {
        // App switching must stay cheap. The autosave timer, window/session lifecycle,
        // power-off, update relaunch, and termination paths still persist session state.
        false
    }

    @discardableResult
    private func saveSessionSnapshotUsingCachedProcessDetectedIndexes(
        includeScrollback: Bool,
        removeWhenEmpty: Bool = false
    ) -> Bool {
        // A watchdog fallback or synchronous updater callback must not retry
        // process or filesystem work on the main actor.
        let resumeIndexes = ProcessDetectedResumeIndexes.cached(
            restorableAgentIndex: SharedLiveAgentIndex.shared.index ?? .empty
        )
        return saveSessionSnapshot(
            includeScrollback: includeScrollback,
            removeWhenEmpty: removeWhenEmpty,
            restorableAgentIndex: resumeIndexes.restorableAgentIndex,
            surfaceResumeBindingIndex: resumeIndexes.surfaceResumeBindingIndex
        )
    }

    /// Captures the live pane-to-PTY identity before the process scan leaves
    /// the main actor.  Plain `ssh` commonly drops the CMUX_* environment when
    /// it is exec'd by a user's shell, so process detection cannot safely use
    /// environment scope alone.  The terminal surface owns the controlling
    /// TTY and is the authoritative mapping for this save pass.
    @MainActor
    func currentSurfaceTTYDeviceBindings()
        -> [SurfaceResumeBindingIndex.PanelKey: Int64] {
        var bindings: [SurfaceResumeBindingIndex.PanelKey: Int64] = [:]
        func appendBindings(from dock: DockSplitStore) {
            for (panelID, panel) in dock.panels {
                guard let terminal = panel as? TerminalPanel,
                      let device = terminal.surface.controllingTTYDeviceIdentifier,
                      device > 0 else {
                    continue
                }
                let key = SurfaceResumeBindingIndex.PanelKey(
                    workspaceId: dock.workspaceId,
                    panelId: panelID
                )
                if bindings[key] == nil {
                    bindings[key] = device
                }
            }
        }
        func appendBindings(from manager: TabManager) {
            for workspace in manager.tabs {
                for (panelID, panel) in workspace.panels {
                    guard let terminal = panel as? TerminalPanel else { continue }
                    let device = workspace.surfaceTTYDevices[panelID]
                        ?? terminal.surface.controllingTTYDeviceIdentifier
                    guard let device, device > 0 else { continue }
                    let key = SurfaceResumeBindingIndex.PanelKey(
                        workspaceId: workspace.id,
                        panelId: panelID
                    )
                    if bindings[key] == nil {
                        bindings[key] = device
                    }
                }
                if let dock = workspace._dockSplit {
                    appendBindings(from: dock)
                }
            }
        }
        // Registered contexts are authoritative when a window id is shared.
        for context in mainWindowContexts.values {
            appendBindings(from: context.tabManager)
            if let dock = context.existingWindowDock() {
                appendBindings(from: dock)
            }
        }
        // A windowless orphan has already left `mainWindowContexts`, but its
        // retained manager still owns the controlling TTYs needed to map plain
        // SSH/tmux processes during the freeze scan. Keep this traversal bounded
        // to routes that can occupy the persisted window budget.
        for route in mainWindowLifecycleCoordinator.eligibleOrphanedRoutesForPersistence() {
            guard let manager = route.tabManager else { continue }
            appendBindings(from: manager)
            if case .live(let dock)? = route.windowDock {
                appendBindings(from: dock)
            }
        }
        return bindings
    }

    @discardableResult
    private func saveSessionSnapshotIncludingProcessDetectedIndexes(
        includeScrollback: Bool,
        removeWhenEmpty: Bool = false
    ) -> Bool {
        // Synchronous lifecycle backstops cannot wait for the authoritative off-main load.
        // Revalidate only the already-cached process generations and argv (an empty agent
        // index when startup has not populated that cache yet). No surface scan runs, so the
        // surface binding index is unavailable and live bindings are not reconciled away.
        let resumeIndexes = ProcessDetectedResumeIndexes.cached(
            restorableAgentIndex: SharedLiveAgentIndex.shared.index ?? .empty
        )
        return saveSessionSnapshot(
            includeScrollback: includeScrollback,
            removeWhenEmpty: removeWhenEmpty,
            restorableAgentIndex: resumeIndexes.restorableAgentIndex,
            surfaceResumeBindingIndex: resumeIndexes.surfaceResumeBindingIndex
        )
    }

    private func saveSessionSnapshotAfterLoadingProcessDetectedIndexes(
        includeScrollback: Bool,
        removeWhenEmpty: Bool = false,
        preserveManualRestoreBackupOnMissingPrimary: Bool = false
    ) {
        let generation = sessionAutosaveCoordinator.nextProcessDetectedSaveGeneration()
        let ttyDeviceBindings = currentSurfaceTTYDeviceBindings()

        Task { @MainActor [weak self] in
            let resumeIndexes = await ProcessDetectedResumeIndexes.load(
                ttyDeviceBindings: ttyDeviceBindings
            )
            guard let self,
                  !self.isTerminatingApp,
                  self.sessionAutosaveCoordinator.isCurrentProcessDetectedSaveGeneration(generation) else { return }
            _ = self.saveSessionSnapshot(
                includeScrollback: includeScrollback,
                removeWhenEmpty: removeWhenEmpty,
                preserveManualRestoreBackupOnMissingPrimary: preserveManualRestoreBackupOnMissingPrimary,
                restorableAgentIndex: resumeIndexes.restorableAgentIndex,
                surfaceResumeBindingIndex: resumeIndexes.surfaceResumeBindingIndex
            )
        }
    }

    fileprivate func recordTypingActivity() {
        sessionAutosaveCoordinator.recordTypingActivity()
    }

    nonisolated static func shouldWriteSessionSnapshotSynchronously(
        isTerminatingApp: Bool,
        includeScrollback: Bool
    ) -> Bool {
        isTerminatingApp && includeScrollback
    }

    nonisolated static func shouldSkipSessionAutosaveForUnchangedFingerprint(
        isTerminatingApp: Bool,
        includeScrollback: Bool,
        previousFingerprint: Int?,
        currentFingerprint: Int?,
        lastPersistedAt: Date,
        now: Date,
        maximumAutosaveSkippableInterval: TimeInterval = 60
    ) -> Bool {
        SessionAutosaveCoordinator.shouldSkipSessionAutosaveForUnchangedFingerprint(
            isTerminatingApp: isTerminatingApp,
            includeScrollback: includeScrollback,
            previousFingerprint: previousFingerprint,
            currentFingerprint: currentFingerprint,
            lastPersistedAt: lastPersistedAt,
            now: now,
            maximumAutosaveSkippableInterval: maximumAutosaveSkippableInterval
        )
    }

    private nonisolated static func hashFrame(_ frame: NSRect, into hasher: inout Hasher) {
        let standardized = frame.standardized
        let quantized = [
            standardized.origin.x,
            standardized.origin.y,
            standardized.size.width,
            standardized.size.height,
        ].map { Int(($0 * 2).rounded()) }
        quantized.forEach { hasher.combine($0) }
    }

    private func persistSessionSnapshot(
        _ snapshot: AppSessionSnapshot?,
        removeWhenEmpty: Bool,
        persistedGeometryData: Data?,
        synchronously: Bool,
        preserveManualRestoreBackupOnMissingPrimary: Bool = false
    ) {
        guard snapshot != nil || removeWhenEmpty || persistedGeometryData != nil else { return }
        installSessionSnapshotOverwriteGuardIfNeeded()
        let snapshot = snapshotAllowedByOverwriteGuard(snapshot)
        sessionSnapshotPersistenceWriter.persist(
            snapshot,
            removeWhenEmpty: removeWhenEmpty,
            persistedGeometryData: persistedGeometryData,
            synchronously: synchronously,
            preserveManualRestoreBackupOnMissingPrimary: preserveManualRestoreBackupOnMissingPrimary
        )
    }

    func sortedMainWindowContextsForSessionSnapshot() -> [MainWindowContext] {
        mainWindowContexts.values.sorted { lhs, rhs in
            let lhsWindow = lhs.window ?? windowForMainWindowId(lhs.windowId)
            let rhsWindow = rhs.window ?? windowForMainWindowId(rhs.windowId)
            let lhsIsKey = lhsWindow?.isKeyWindow ?? false
            let rhsIsKey = rhsWindow?.isKeyWindow ?? false
            if lhsIsKey != rhsIsKey {
                return lhsIsKey && !rhsIsKey
            }
            return lhs.windowId.uuidString < rhs.windowId.uuidString
        }
    }

    private func buildSessionSnapshot(
        includeScrollback: Bool,
        restorableAgentIndex suppliedRestorableAgentIndex: RestorableAgentSessionIndex? = nil,
        surfaceResumeBindingIndex suppliedSurfaceResumeBindingIndex: SurfaceResumeBindingIndex? = nil
    ) -> AppSessionSnapshot? {
        buildSessionSnapshotResult(
            includeScrollback: includeScrollback,
            restorableAgentIndex: suppliedRestorableAgentIndex,
            surfaceResumeBindingIndex: suppliedSurfaceResumeBindingIndex
        ).snapshot
    }

    private func buildSessionSnapshotResult(
        includeScrollback: Bool,
        restorableAgentIndex suppliedRestorableAgentIndex: RestorableAgentSessionIndex? = nil,
        surfaceResumeBindingIndex suppliedSurfaceResumeBindingIndex: SurfaceResumeBindingIndex? = nil
    ) -> (snapshot: AppSessionSnapshot?, didRemoveCrashDiagnosticData: Bool) {
        let preflightRoutes = orderedSessionRouteSnapshots(
            restorableAgentIndex: suppliedRestorableAgentIndex,
            surfaceResumeBindingIndex: suppliedSurfaceResumeBindingIndex,
            freezeWindowlessRoutes: includeScrollback
        )
        guard !preflightRoutes.isEmpty else { return (nil, false) }
        let restorableAgentIndex = suppliedRestorableAgentIndex ?? RestorableAgentSessionIndex.load()
        let routes = suppliedRestorableAgentIndex == nil
            ? orderedSessionRouteSnapshots(
                restorableAgentIndex: restorableAgentIndex,
                surfaceResumeBindingIndex: suppliedSurfaceResumeBindingIndex,
                freezeWindowlessRoutes: includeScrollback
            )
            : preflightRoutes
        var windows: [SessionWindowSnapshot] = []
        var didRemoveCrashDiagnosticData = false
        let createdAt = Date().timeIntervalSince1970
        for route in routes {
            let windowSnapshot: SessionWindowSnapshot
            switch route {
            case .live(let liveRoute):
                windowSnapshot = sessionWindowSnapshot(
                    for: liveRoute,
                    includeScrollback: includeScrollback,
                    restorableAgentIndex: restorableAgentIndex,
                    surfaceResumeBindingIndex: suppliedSurfaceResumeBindingIndex
                )
            case .frozen(_, let frozenWindowSnapshot):
                windowSnapshot = frozenWindowSnapshot.respectingScrollbackInclusion(
                    includeScrollback
                )
            }

            let pruned = SessionPersistencePolicy.pruningCmuxCrashDiagnosticWindows(
                from: AppSessionSnapshot(
                    version: SessionSnapshotSchema.currentVersion,
                    createdAt: createdAt,
                    windows: [windowSnapshot]
                )
            )
            didRemoveCrashDiagnosticData = didRemoveCrashDiagnosticData || pruned.removedAny
            guard let prunedWindow = pruned.snapshot?.windows.first else {
                if case .frozen(let windowId, _) = route {
                    mainWindowLifecycleCoordinator.removeFrozenOrphanRoute(
                        windowId: windowId
                    )
                }
                continue
            }
            windows.append(prunedWindow)
            if windows.count >= SessionPersistencePolicy.maxWindowsPerSnapshot {
                break
            }
        }

        guard !windows.isEmpty else { return (nil, didRemoveCrashDiagnosticData) }
        let snapshot = AppSessionSnapshot(
            version: SessionSnapshotSchema.currentVersion,
            createdAt: createdAt,
            windows: windows,
            scrollbackCapturedAt: includeScrollback ? createdAt : nil
        )
        return (snapshot, didRemoveCrashDiagnosticData)
    }

    func sessionWindowSnapshot(
        for context: MainWindowContext,
        includeScrollback: Bool,
        restorableAgentIndex: RestorableAgentSessionIndex,
        surfaceResumeBindingIndex: SurfaceResumeBindingIndex? = nil,
        downgradeStoredProcessDetectedResumeBindingsWhenDetectionUnavailable: Bool = false
    ) -> SessionWindowSnapshot {
        sessionWindowSnapshot(
            for: registeredMainWindowRouteSnapshot(for: context),
            includeScrollback: includeScrollback,
            restorableAgentIndex: restorableAgentIndex,
            surfaceResumeBindingIndex: surfaceResumeBindingIndex,
            downgradeStoredProcessDetectedResumeBindingsWhenDetectionUnavailable:
                downgradeStoredProcessDetectedResumeBindingsWhenDetectionUnavailable
        )
    }

    func sessionWindowSnapshot(
        for route: MainWindowRouteSnapshot,
        includeScrollback: Bool,
        restorableAgentIndex: RestorableAgentSessionIndex,
        surfaceResumeBindingIndex: SurfaceResumeBindingIndex? = nil,
        downgradeStoredProcessDetectedResumeBindingsWhenDetectionUnavailable: Bool = false
    ) -> SessionWindowSnapshot {
        let tabManagerSnapshot = route.tabManager.sessionSnapshot(
            includeScrollback: includeScrollback,
            restorableAgentIndex: restorableAgentIndex,
            surfaceResumeBindingIndex: surfaceResumeBindingIndex,
            downgradeStoredProcessDetectedResumeBindingsWhenDetectionUnavailable:
                downgradeStoredProcessDetectedResumeBindingsWhenDetectionUnavailable
        )

        let window = route.window
        // Fold the live window's current frame into its per-config ring so the
        // saved snapshot always carries the freshest geometry for the current
        // configuration (subject to the capture firewall).
        if let window {
            captureWindowConfigFrame(window, reason: "sessionSnapshot")
        }
        return SessionWindowSnapshot(
            windowId: route.windowId,
            frame: window.map { SessionRectSnapshot($0.frame) },
            display: displaySnapshot(for: window),
            tabManager: tabManagerSnapshot,
            sidebar: SessionSidebarSnapshot(
                isVisible: route.sidebar.isVisible,
                selection: SessionSidebarSelection(selection: route.sidebarSelection.selection),
                width: SessionPersistencePolicy.sanitizedSidebarWidth(Double(route.sidebar.persistedWidth))
            ),
            configFrames: windowConfigFrames[route.windowId]?.entries,
            dock: route.dock?.sessionSnapshot(
                includeScrollback: includeScrollback,
                restorableAgentIndex: restorableAgentIndex,
                surfaceResumeBindingIndex: surfaceResumeBindingIndex,
                downgradeStoredProcessDetectedResumeBindingsWhenDetectionUnavailable:
                    downgradeStoredProcessDetectedResumeBindingsWhenDetectionUnavailable
            )
        )
    }

    func sessionSidebarSnapshot(for context: MainWindowContext) -> SessionSidebarSnapshot {
        SessionSidebarSnapshot(
            // A sidebar hidden only because the window was too narrow is still wanted.
            isVisible: context.sidebarState.isVisible || context.sidebarState.isAutoCollapsed,
            selection: SessionSidebarSelection(selection: context.sidebarSelectionState.selection),
            width: SessionPersistencePolicy.sanitizedSidebarWidth(
                Double(context.sidebarState.persistedWidth)
            )
        )
    }

    /// Builds a bounded value snapshot for a route that is not represented by a
    /// live `MainWindowContext` (for example, a windowless recoverable owner).
    private func sessionWindowSnapshot(
        windowId: UUID,
        tabManager: TabManager,
        window: NSWindow?,
        sidebarSnapshot: SessionSidebarSnapshot,
        includeScrollback: Bool,
        restorableAgentIndex: RestorableAgentSessionIndex,
        surfaceResumeBindingIndex: SurfaceResumeBindingIndex? = nil
    ) -> SessionWindowSnapshot {
        let tabManagerSnapshot = tabManager.sessionSnapshot(
            includeScrollback: includeScrollback,
            restorableAgentIndex: restorableAgentIndex,
            surfaceResumeBindingIndex: surfaceResumeBindingIndex
        )
        if let window {
            captureWindowConfigFrame(window, reason: "sessionSnapshot")
        }
        let dockSnapshot = existingWindowDock(forWindowId: windowId)?.sessionSnapshot(
            includeScrollback: includeScrollback,
            restorableAgentIndex: restorableAgentIndex,
            surfaceResumeBindingIndex: surfaceResumeBindingIndex
        )
        return SessionWindowSnapshot(
            windowId: windowId,
            frame: window.map { SessionRectSnapshot($0.frame) },
            display: displaySnapshot(for: window),
            tabManager: tabManagerSnapshot,
            sidebar: sidebarSnapshot,
            configFrames: windowConfigFrames[windowId]?.entries,
            dock: dockSnapshot
        )
    }

#if DEBUG
    private func debugLogSessionSaveSnapshot(
        _ snapshot: AppSessionSnapshot,
        includeScrollback: Bool
    ) {
        cmuxDebugLog(
            "session.save includeScrollback=\(includeScrollback ? 1 : 0) " +
                "windows=\(snapshot.windows.count)"
        )
        for (index, windowSnapshot) in snapshot.windows.enumerated() {
            let workspaceCount = windowSnapshot.tabManager.workspaces.count
            let selectedWorkspace = windowSnapshot.tabManager.selectedWorkspaceIndex.map(String.init) ?? "nil"
            cmuxDebugLog(
                "session.save.window idx=\(index) " +
                    "frame={\(sessionRectLogDescription(windowSnapshot.frame))} " +
                    "display={\(debugSessionDisplayDescription(windowSnapshot.display))} " +
                    "workspaces=\(workspaceCount) selected=\(selectedWorkspace)"
            )
        }
    }

    func sessionRectLogDescription(_ rect: SessionRectSnapshot?) -> String {
        guard let rect else { return "nil" }
        return "x=\(debugSessionNumber(rect.x)) y=\(debugSessionNumber(rect.y)) " +
            "w=\(debugSessionNumber(rect.width)) h=\(debugSessionNumber(rect.height))"
    }

    func nsRectLogDescription(_ rect: NSRect?) -> String {
        guard let rect else { return "nil" }
        return "x=\(debugSessionNumber(Double(rect.origin.x))) " +
            "y=\(debugSessionNumber(Double(rect.origin.y))) " +
            "w=\(debugSessionNumber(Double(rect.size.width))) " +
            "h=\(debugSessionNumber(Double(rect.size.height)))"
    }

    private func debugSessionDisplayDescription(_ display: SessionDisplaySnapshot?) -> String {
        guard let display else { return "nil" }
        let displayIdText = display.displayID.map(String.init) ?? "nil"
        return "id=\(displayIdText) " +
            "frame={\(sessionRectLogDescription(display.frame))} " +
            "visible={\(sessionRectLogDescription(display.visibleFrame))}"
    }

    private func debugSessionNumber(_ value: Double) -> String {
        String(format: "%.1f", value)
    }
#endif

    // Internal (not private): the test target's main-window testing seams
    // (cmuxTests/AppDelegateMainWindowTestingSupport.swift, via @testable
    // import) drive the same registration paths.
    func notifyMainWindowContextsDidChange() {
        NotificationCenter.default.post(name: .mainWindowContextsDidChange, object: self)
    }

    func ensureMobileWorkspaceListObserver(for tabManager: TabManager) {
        let id = ObjectIdentifier(tabManager)
        let configStore = mainWindowContext(for: tabManager)?.cmuxConfigStore
        if let observer = mobileWorkspaceListObservers[id] {
            observer.updateConfigStore(configStore)
        } else {
            mobileWorkspaceListObservers[id] = MobileWorkspaceListObserver(
                tabManager: tabManager,
                sidebarUnread: notificationStore?.sidebarUnread,
                configStore: configStore
            )
        }
    }

    private func removeMobileWorkspaceListObserverIfUnused(for tabManager: TabManager) {
        guard !mainWindowContexts.values.contains(where: { $0.tabManager === tabManager }) else {
            return
        }
        mobileWorkspaceListObservers.removeValue(forKey: ObjectIdentifier(tabManager))
    }

    private func finalizeRejectedMainWindowRegistrationIfUnowned(_ tabManager: TabManager) {
        guard !ownsMainWindowTabManager(tabManager) else { return }
        tabManager.finalizeAllWorkspacesForWindowClose()
    }

    /// Register a terminal window with the AppDelegate so menu commands and socket control
    /// can target whichever window is currently active.
    func registerMainWindow(
        _ window: NSWindow,
        windowId: UUID,
        tabManager: TabManager,
        sidebarState: SidebarState,
        sidebarSelectionState: SidebarSelectionState,
        fileExplorerState: FileExplorerState? = nil,
        cmuxConfigStore: CmuxConfigStore? = nil
    ) {
        let key = ObjectIdentifier(window)
        let exactContextOwner = mainWindowContext(forExactWindowIdentity: window)
        let exactIdentityOwner = exactContextOwner.map { context in
            (windowId: context.windowId, tabManager: context.tabManager)
        } ?? recoverableMainWindowIdentity(forExactWindow: window)
        if let exactIdentityOwner,
           exactIdentityOwner.windowId != windowId || exactIdentityOwner.tabManager !== tabManager {
#if DEBUG
            cmuxDebugLog(
                "mainWindow.register.exactOwnerMismatch supplied=\(String(windowId.uuidString.prefix(8))) " +
                    "owner=\(String(exactIdentityOwner.windowId.uuidString.prefix(8)))"
            )
#endif
            finalizeRejectedMainWindowRegistrationIfUnowned(tabManager)
            return
        }
        if let windowIdOwner = mainWindowContexts.values.first(where: { $0.windowId == windowId }),
           windowIdOwner.tabManager !== tabManager {
#if DEBUG
            cmuxDebugLog(
                "mainWindow.register.windowIdOwnerMismatch windowId=\(String(windowId.uuidString.prefix(8)))"
            )
#endif
            finalizeRejectedMainWindowRegistrationIfUnowned(tabManager)
            window.orderOut(nil)
            window.close()
            return
        }
        guard !tabManager.isFinalizedForWindowClose else {
            mainWindowVisibilityController.commitClose(window)
            window.orderOut(nil)
            window.close()
            return
        }
        guard !mainWindowVisibilityController.hasCommittedClose(for: window) else {
            // SwiftUI can invoke the window accessor once more while dismantling
            // a retained NSWindow. A committed close is authoritative: never
            // recreate its context or give its terminal graph a respawn route.
            finalizeRejectedMainWindowRegistrationIfUnowned(tabManager)
            return
        }
        let recoverableRoute = recoverableMainWindowRoute(windowId: windowId)
        if let recoverableRoute,
           recoverableRoute.tabManager !== tabManager {
#if DEBUG
            cmuxDebugLog(
                "mainWindow.register.recoverableOwnerMismatch windowId=\(String(windowId.uuidString.prefix(8)))"
            )
#endif
            finalizeRejectedMainWindowRegistrationIfUnowned(tabManager)
            window.orderOut(nil)
            window.close()
            return
        }
        if let tabManagerOwnerWindowId = self.windowId(for: tabManager),
           tabManagerOwnerWindowId != windowId {
#if DEBUG
            cmuxDebugLog(
                "mainWindow.register.tabManagerOwnerMismatch supplied=\(String(windowId.uuidString.prefix(8))) " +
                    "owner=\(String(tabManagerOwnerWindowId.uuidString.prefix(8)))"
            )
#endif
            finalizeRejectedMainWindowRegistrationIfUnowned(tabManager)
            window.orderOut(nil)
            window.close()
            return
        }
#if DEBUG
        let priorManagerToken = debugManagerToken(self.tabManager)
        #endif
        if let existing = mainWindowContexts[key] {
            tabManager.window = window
            tabManager.windowId = existing.windowId
            existing.window = window
            let effectiveFileExplorer = fileExplorerState ?? existing.fileExplorerState
            if let fileExplorerState {
                existing.fileExplorerState = fileExplorerState
            }
            existing.keyboardFocusCoordinator.update(
                window: window,
                tabManager: tabManager,
                fileExplorerState: effectiveFileExplorer
            )
            if let cmuxConfigStore {
                existing.cmuxConfigStore = cmuxConfigStore
            }
            existing.closeObserver = WindowCloseObserver(window: window) { [weak self] in self?.unregisterMainWindow($0) }
        } else if let existing = mainWindowContexts.values.first(where: { $0.windowId == windowId }) {
            if let existingWindow = existing.window,
               existingWindow !== window,
               existingWindow.isVisible || existingWindow.isMiniaturized {
#if DEBUG
                cmuxDebugLog(
                    "mainWindow.register.duplicateIgnored windowId=\(String(windowId.uuidString.prefix(8))) " +
                        "existing={\(debugWindowToken(existingWindow))} duplicate={\(debugWindowToken(window))}"
                )
#endif
                existing.tabManager.window = existingWindow
                existing.tabManager.windowId = existing.windowId
                existing.keyboardFocusCoordinator.update(
                    window: existingWindow,
                    tabManager: existing.tabManager,
                    fileExplorerState: existing.fileExplorerState
                )
                finalizeRejectedMainWindowRegistrationIfUnowned(tabManager)
                window.orderOut(nil)
                window.close()
                return
            }
            tabManager.window = window
            tabManager.windowId = windowId
            existing.window = window
            let effectiveFileExplorer = fileExplorerState ?? existing.fileExplorerState
            if let fileExplorerState {
                existing.fileExplorerState = fileExplorerState
            }
            existing.keyboardFocusCoordinator.update(
                window: window,
                tabManager: tabManager,
                fileExplorerState: effectiveFileExplorer
            )
            if let cmuxConfigStore {
                existing.cmuxConfigStore = cmuxConfigStore
            }
            reindexMainWindowContextIfNeeded(existing, for: window)
            existing.closeObserver = WindowCloseObserver(window: window) { [weak self] in self?.unregisterMainWindow($0) }
        } else {
            let proposedContext = MainWindowContext(
                windowId: windowId,
                tabManager: tabManager,
                sidebarState: sidebarState,
                sidebarSelectionState: sidebarSelectionState,
                fileExplorerState: fileExplorerState,
                cmuxConfigStore: cmuxConfigStore,
                window: window,
                workspaceTerminalFontSizeArbiter:
                    workspaceTerminalFontSizeArbiter
            )
            guard let context = mainWindowLifecycleCoordinator.register(
                proposedContext,
                lookupKey: key
            ) else {
#if DEBUG
                cmuxDebugLog(
                    "mainWindow.register.lifecycleCollision windowId=\(String(windowId.uuidString.prefix(8))) " +
                        "window={\(debugWindowToken(window))}"
                )
#endif
                finalizeRejectedMainWindowRegistrationIfUnowned(tabManager)
                window.orderOut(nil)
                window.close()
                return
            }
            tabManager.window = window
            tabManager.windowId = context.windowId
            context.window = window
            let effectiveFileExplorer = fileExplorerState ?? context.fileExplorerState
            if let fileExplorerState {
                context.fileExplorerState = fileExplorerState
            }
            context.keyboardFocusCoordinator.update(
                window: window,
                tabManager: tabManager,
                fileExplorerState: effectiveFileExplorer
            )
            if let cmuxConfigStore {
                context.cmuxConfigStore = cmuxConfigStore
            }
            context.closeObserver = WindowCloseObserver(window: window) { [weak self] in self?.unregisterMainWindow($0) }
        }
        if recoverableRoute?.tabManager === tabManager {
            adoptRecoverableMainWindowRoute(windowId: windowId)
        }
        commandPaletteWindowStore.registerWindow(windowId)

#if DEBUG
        cmuxDebugLog(
            "mainWindow.register windowId=\(String(windowId.uuidString.prefix(8))) window={\(debugWindowToken(window))} manager=\(debugManagerToken(tabManager)) priorActiveMgr=\(priorManagerToken) \(debugShortcutRouteSnapshot())"
        )
#endif
        ensureSocketListenerIfEnabled(tabManager: tabManager, source: "mainWindow.register")
        ensureMobileWorkspaceListObserver(for: tabManager)
        notifyMainWindowContextsDidChange()
        if window.isKeyWindow {
            setActiveMainWindow(window)
        }

        attemptStartupSessionRestoreAndSaveIfNeeded(primaryWindow: window)
        presentCloudWelcomeIfNeeded(over: window)
    }

    /// In release builds, once per Mac after the first main window is up. Tests
    /// never see it; debug builds can open it from Help when needed.
    private func presentCloudWelcomeIfNeeded(over window: NSWindow) {
#if DEBUG
        // Keep the first-run welcome available from Help while iterating on the
        // app, but do not interrupt every development launch with it.
        return
#else
        let env = ProcessInfo.processInfo.environment
        guard !isRunningUnderXCTestCached, !isRunningUnderXCTest(env), env["CMUX_UI_TEST_MODE"] != "1" else { return }
        // Next turn of the main loop, so the window is on screen to place it over.
        DispatchQueue.main.async { [weak self, weak window] in
            self?.cloudWelcomeWindowController.presentIfNeeded(over: window)
        }
#endif
    }

#if DEBUG
    func sessionSnapshotForTesting(includeScrollback: Bool = false) -> AppSessionSnapshot? {
        buildSessionSnapshot(includeScrollback: includeScrollback)
    }
#endif

    /// Lifted to ``CmuxWindowing/MainWindowSummary``; aliased so existing
    /// `AppDelegate.MainWindowSummary` references stay source-identical.
    typealias MainWindowSummary = CmuxWindowing.MainWindowSummary

    struct WindowMoveTarget: Identifiable {
        let windowId: UUID
        let label: String
        let tabManager: TabManager
        let isCurrentWindow: Bool

        var id: UUID { windowId }
    }

    struct WorkspaceMoveTarget: Identifiable {
        let windowId: UUID
        let workspaceId: UUID
        let windowLabel: String
        let workspaceTitle: String
        let tabManager: TabManager
        let isCurrentWindow: Bool

        var id: String { "\(windowId.uuidString):\(workspaceId.uuidString)" }
        var label: String {
            isCurrentWindow ? workspaceTitle : "\(workspaceTitle) (\(windowLabel))"
        }
    }

    func windowMoveTargets(referenceWindowId: UUID?) -> [WindowMoveTarget] {
        let orderedSummaries = orderedMainWindowSummaries(referenceWindowId: referenceWindowId)
        let labels = windowLabelsById(orderedSummaries: orderedSummaries, referenceWindowId: referenceWindowId)
        return orderedSummaries.compactMap { summary in
            guard let manager = tabManagerFor(windowId: summary.windowId) else { return nil }
            let label = labels[summary.windowId] ?? "Window"
            return WindowMoveTarget(
                windowId: summary.windowId,
                label: label,
                tabManager: manager,
                isCurrentWindow: summary.windowId == referenceWindowId
            )
        }
    }

    func workspaceMoveTargets(excludingWorkspaceId: UUID? = nil, referenceWindowId: UUID?) -> [WorkspaceMoveTarget] {
        let orderedSummaries = orderedMainWindowSummaries(referenceWindowId: referenceWindowId)
        let labels = windowLabelsById(orderedSummaries: orderedSummaries, referenceWindowId: referenceWindowId)

        var targets: [WorkspaceMoveTarget] = []
        targets.reserveCapacity(orderedSummaries.reduce(0) { partial, summary in
            partial + summary.workspaceCount
        })

        for summary in orderedSummaries {
            guard let manager = tabManagerFor(windowId: summary.windowId) else { continue }
            let windowLabel = labels[summary.windowId] ?? "Window"
            let isCurrentWindow = summary.windowId == referenceWindowId
            for workspace in manager.tabs {
                if workspace.id == excludingWorkspaceId {
                    continue
                }
                targets.append(
                    WorkspaceMoveTarget(
                        windowId: summary.windowId,
                        workspaceId: workspace.id,
                        windowLabel: windowLabel,
                        workspaceTitle: workspaceDisplayName(workspace),
                        tabManager: manager,
                        isCurrentWindow: isCurrentWindow
                    )
                )
            }
        }

        return targets
    }

    @discardableResult
    func moveWorkspaceToWindow(workspaceId: UUID, windowId: UUID, atIndex: Int? = nil, focus: Bool = true) -> Bool {
        guard let sourceManager = tabManagerFor(tabId: workspaceId),
              let destinationManager = tabManagerFor(windowId: windowId) else {
            return false
        }

        if sourceManager === destinationManager {
            if focus {
                destinationManager.focusTab(workspaceId, suppressFlash: true)
                _ = focusMainWindow(windowId: windowId)
                TerminalController.shared.setActiveTabManager(destinationManager)
            }
            return true
        }

        guard let workspace = sourceManager.detachWorkspace(tabId: workspaceId) else { return false }
        destinationManager.attachWorkspace(workspace, at: atIndex, select: focus)

        if focus {
            _ = focusMainWindow(windowId: windowId)
            TerminalController.shared.setActiveTabManager(destinationManager)
        }
        return true
    }

    @discardableResult
    func moveWorkspaceToNewWindow(workspaceId: UUID, focus: Bool = true) -> UUID? {
        // Resolve the owner before creating the destination. The active/fallback
        // window may differ from the workspace's source, especially when moving
        // a workspace out of a native fullscreen window.
        let sourceWindow = mainWindowContainingWorkspace(workspaceId)
        let windowId = createMainWindow(sourceWindow: sourceWindow)
        guard let destinationManager = tabManagerFor(windowId: windowId) else { return nil }
        let bootstrapWorkspaceId = destinationManager.tabs.first?.id

        guard moveWorkspaceToWindow(workspaceId: workspaceId, windowId: windowId, focus: focus) else {
            _ = closeMainWindow(windowId: windowId, recordHistory: false)
            return nil
        }

        // Remove the bootstrap workspace from the new window once the moved workspace arrives.
        if let bootstrapWorkspaceId,
           bootstrapWorkspaceId != workspaceId,
           let bootstrapWorkspace = destinationManager.tabs.first(where: { $0.id == bootstrapWorkspaceId }),
           destinationManager.tabs.count > 1 {
            destinationManager.closeWorkspace(bootstrapWorkspace, recordHistory: false)
        }
        return windowId
    }

    func locateBonsplitSurface(tabId: UUID) -> (windowId: UUID, workspaceId: UUID, panelId: UUID, tabManager: TabManager)? {
        let bonsplitTabId = TabID(uuid: tabId)
        for context in mainWindowContexts.values {
            for workspace in context.tabManager.tabs {
                if let panelId = workspace.panelIdFromSurfaceId(bonsplitTabId) {
                    return (context.windowId, workspace.id, panelId, context.tabManager)
                }
            }
        }
        for route in recoverableMainWindowRoutes() {
            guard let manager = route.tabManager else { continue }
            for workspace in manager.tabs {
                if let panelId = workspace.panelIdFromSurfaceId(bonsplitTabId) {
                    return (route.windowId, workspace.id, panelId, manager)
                }
            }
        }
        return nil
    }

    @discardableResult
    func moveSurface(
        panelId: UUID,
        toWorkspace targetWorkspaceId: UUID,
        targetPane: PaneID? = nil,
        targetIndex: Int? = nil,
        splitTarget: (orientation: SplitOrientation, insertFirst: Bool)? = nil,
        focus: Bool = true,
        focusWindow: Bool = true
    ) -> Bool {
#if DEBUG
        let moveStart = ProcessInfo.processInfo.systemUptime
        let splitLabel = splitTarget.map { split in
            "\(split.orientation.rawValue):\(split.insertFirst ? 1 : 0)"
        } ?? "none"
        func elapsedMs(since start: TimeInterval) -> String {
            let ms = (ProcessInfo.processInfo.systemUptime - start) * 1000
            return String(format: "%.2f", ms)
        }
        cmuxDebugLog(
            "surface.move.begin panel=\(panelId.uuidString.prefix(5)) targetWs=\(targetWorkspaceId.uuidString.prefix(5)) " +
            "targetPane=\(targetPane?.id.uuidString.prefix(5) ?? "auto") targetIndex=\(targetIndex.map(String.init) ?? "nil") " +
            "split=\(splitLabel) focus=\(focus ? 1 : 0) focusWindow=\(focusWindow ? 1 : 0)"
        )
#endif
        guard let source = locateSurface(surfaceId: panelId) else {
#if DEBUG
            cmuxDebugLog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=sourcePanelNotFound elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
        guard let sourceWorkspace = source.tabManager.tabs.first(where: { $0.id == source.workspaceId }) else {
#if DEBUG
            cmuxDebugLog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=sourceWorkspaceMissing elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
        guard let destinationManager = tabManagerFor(tabId: targetWorkspaceId) else {
#if DEBUG
            cmuxDebugLog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=destinationManagerMissing elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
        guard let destinationWorkspace = destinationManager.tabs.first(where: { $0.id == targetWorkspaceId }) else {
#if DEBUG
            cmuxDebugLog("surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=destinationWorkspaceMissing elapsedMs=\(elapsedMs(since: moveStart))")
#endif
            return false
        }
#if DEBUG
        cmuxDebugLog(
            "surface.move.route panel=\(panelId.uuidString.prefix(5)) sourceWs=\(sourceWorkspace.id.uuidString.prefix(5)) " +
            "sourceWin=\(source.windowId.uuidString.prefix(5)) destinationWs=\(destinationWorkspace.id.uuidString.prefix(5)) " +
            "sameWorkspace=\(destinationWorkspace.id == sourceWorkspace.id ? 1 : 0)"
        )
#endif

        guard destinationWorkspace.acceptsSurface(from: sourceWorkspace, panelID: panelId) else { return false }

        let resolvedTargetPane = targetPane.flatMap { pane in
            destinationWorkspace.bonsplitController.allPaneIds.first(where: { $0 == pane })
        } ?? destinationWorkspace.bonsplitController.focusedPaneId
            ?? destinationWorkspace.bonsplitController.allPaneIds.first

        guard let resolvedTargetPane else {
#if DEBUG
            cmuxDebugLog(
                "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=targetPaneMissing " +
                "destinationWs=\(destinationWorkspace.id.uuidString.prefix(5)) elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }

        if destinationWorkspace.id == sourceWorkspace.id {
            if let splitTarget {
                guard let sourceTabId = sourceWorkspace.surfaceIdFromPanelId(panelId),
                      sourceWorkspace.splitPaneMovingTab(
                        resolvedTargetPane,
                        orientation: splitTarget.orientation,
                        movingTab: sourceTabId,
                        insertFirst: splitTarget.insertFirst,
                        focusIntent: focus ? .activateMovedTab : .preserveCurrent
                      ) != nil else {
#if DEBUG
                    cmuxDebugLog(
                        "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=sameWorkspaceSplitFailed " +
                        "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) split=\(splitLabel) " +
                        "elapsedMs=\(elapsedMs(since: moveStart))"
                    )
#endif
                    return false
                }
                if focus {
                    source.tabManager.focusTab(sourceWorkspace.id, surfaceId: panelId, suppressFlash: true)
                }
#if DEBUG
                cmuxDebugLog(
                    "surface.move.end panel=\(panelId.uuidString.prefix(5)) path=sameWorkspaceSplit moved=1 " +
                    "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) elapsedMs=\(elapsedMs(since: moveStart))"
                )
#endif
                return true
            }

            let moved = sourceWorkspace.moveSurface(
                panelId: panelId,
                toPane: resolvedTargetPane,
                atIndex: targetIndex,
                focus: focus
            )
#if DEBUG
            cmuxDebugLog(
                "surface.move.end panel=\(panelId.uuidString.prefix(5)) path=sameWorkspaceMove moved=\(moved ? 1 : 0) " +
                "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) targetIndex=\(targetIndex.map(String.init) ?? "nil") " +
                "elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return moved
        }

        let sourcePane = sourceWorkspace.paneId(forPanelId: panelId)
        let sourceIndex = sourceWorkspace.indexInPane(forPanelId: panelId)
#if DEBUG
        let detachStart = ProcessInfo.processInfo.systemUptime
#endif

        guard let detached = sourceWorkspace.detachSurface(panelId: panelId) else {
#if DEBUG
            cmuxDebugLog(
                "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=detachFailed " +
                "elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }
#if DEBUG
        let detachMs = elapsedMs(since: detachStart)
        let attachStart = ProcessInfo.processInfo.systemUptime
#endif
        guard destinationWorkspace.attachDetachedSurface(
            detached,
            inPane: resolvedTargetPane,
            atIndex: targetIndex,
            focus: focus
        ) != nil else {
            rollbackDetachedSurface(
                detached,
                to: sourceWorkspace,
                sourcePane: sourcePane,
                sourceIndex: sourceIndex,
                focus: focus
            )
#if DEBUG
            cmuxDebugLog(
                "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=attachFailed " +
                "detachMs=\(detachMs) elapsedMs=\(elapsedMs(since: moveStart))"
            )
#endif
            return false
        }
#if DEBUG
        let attachMs = elapsedMs(since: attachStart)
        var splitMs = "0.00"
#endif

        if let splitTarget {
#if DEBUG
            let splitStart = ProcessInfo.processInfo.systemUptime
#endif
            guard let movedTabId = destinationWorkspace.surfaceIdFromPanelId(panelId),
                  destinationWorkspace.splitPaneMovingTab(
                    resolvedTargetPane,
                    orientation: splitTarget.orientation,
                    movingTab: movedTabId,
                    insertFirst: splitTarget.insertFirst,
                    focusIntent: focus ? .activateMovedTab : .preserveCurrent
                  ) != nil else {
                if let detachedFromDestination = destinationWorkspace.detachSurface(panelId: panelId) {
                    rollbackDetachedSurface(
                        detachedFromDestination,
                        to: sourceWorkspace,
                        sourcePane: sourcePane,
                        sourceIndex: sourceIndex,
                        focus: focus
                    )
                }
#if DEBUG
                cmuxDebugLog(
                    "surface.move.fail panel=\(panelId.uuidString.prefix(5)) reason=postAttachSplitFailed " +
                    "detachMs=\(detachMs) attachMs=\(attachMs) elapsedMs=\(elapsedMs(since: moveStart))"
                )
#endif
                return false
            }
#if DEBUG
            splitMs = elapsedMs(since: splitStart)
#endif
        }

#if DEBUG
        let cleanupStart = ProcessInfo.processInfo.systemUptime
#endif
        cleanupEmptySourceWorkspaceAfterSurfaceMove(
            sourceWorkspace: sourceWorkspace,
            sourceManager: source.tabManager,
            sourceWindowId: source.windowId
        )
#if DEBUG
        let cleanupMs = elapsedMs(since: cleanupStart)
        let focusStart = ProcessInfo.processInfo.systemUptime
#endif

        if focus {
            let destinationWindowId = focusWindow ? windowId(for: destinationManager) : nil
            if let destinationWindowId {
                _ = focusMainWindow(windowId: destinationWindowId)
            }
            destinationManager.focusTab(targetWorkspaceId, surfaceId: panelId, suppressFlash: true)
            if let destinationWindowId {
                reassertCrossWindowSurfaceMoveFocusIfNeeded(
                    destinationWindowId: destinationWindowId,
                    sourceWindowId: source.windowId,
                    destinationWorkspaceId: targetWorkspaceId,
                    destinationPanelId: panelId,
                    destinationManager: destinationManager
                )
            }
        }
#if DEBUG
        let focusMs = elapsedMs(since: focusStart)
        cmuxDebugLog(
            "surface.move.end panel=\(panelId.uuidString.prefix(5)) path=crossWorkspace moved=1 " +
            "sourceWs=\(sourceWorkspace.id.uuidString.prefix(5)) destinationWs=\(destinationWorkspace.id.uuidString.prefix(5)) " +
            "targetPane=\(resolvedTargetPane.id.uuidString.prefix(5)) targetIndex=\(targetIndex.map(String.init) ?? "nil") " +
            "split=\(splitLabel) detachMs=\(detachMs) attachMs=\(attachMs) splitMs=\(splitMs) " +
            "cleanupMs=\(cleanupMs) focusMs=\(focusMs) elapsedMs=\(elapsedMs(since: moveStart))"
        )
#endif

        return true
    }

    @discardableResult
    /// Every workspace whose panes are local surface resources, across all main windows.
    func surfaceCatalogWorkspaces() -> [Workspace] {
        var managers: [TabManager] = mainWindowContexts.values.map(\.tabManager)
        if let tabManager, !managers.contains(where: { $0 === tabManager }) {
            managers.append(tabManager)
        }
        return managers.flatMap(\.tabs)
    }

    @discardableResult
    func focusScriptableMainWindow(windowId: UUID, bringToFront shouldBringToFront: Bool) -> Bool {
        guard let state = scriptableMainWindow(windowId: windowId),
              let window = state.window else {
            return false
        }
        setActiveMainWindow(window)
        if shouldBringToFront {
            bringToFront(window)
        }
        return true
    }

    @discardableResult
    func addWorkspace(
        windowId: UUID,
        workingDirectory: String? = nil,
        bringToFront shouldBringToFront: Bool = false,
        select: Bool? = nil,
        placementOverride: WorkspacePlacement? = nil
    ) -> UUID? {
        guard let state = scriptableMainWindow(windowId: windowId) else { return nil }
        if shouldBringToFront, let window = state.window {
            setActiveMainWindow(window)
            bringToFront(window)
        }
        guard let workspace = state.tabManager.addWorkspaceIfActive(
            workingDirectory: workingDirectory,
            select: select ?? shouldBringToFront,
            placementOverride: placementOverride
        ) else { return nil }
        return workspace.id
    }

    /// Routes the sidebar's trailing workspace action through the window that
    /// owns that sidebar, without changing whichever main window is active.
    func createWorkspaceAtEndFromSidebar(
        windowId: UUID,
        tabManager: TabManager
    ) {
        // Remote targets and a configured `ui.newWorkspace.action` go through
        // the shared empty-area path; the plain local case keeps the
        // owning-window route below.
        if sidebarEmptyAreaUsesRemoteNewWorkspaceRouting(tabManager: tabManager)
            || sidebarEmptyAreaHasConfiguredNewWorkspaceAction(tabManager: tabManager) {
            performSidebarEmptyAreaNewWorkspaceAction(tabManager: tabManager)
        } else if addWorkspace(
            windowId: windowId,
            bringToFront: false,
            select: true,
            placementOverride: .end
        ) == nil {
            // Keep previews and transitional windows usable while the
            // per-window context is being registered.
            tabManager.addWorkspaceIfActive(placementOverride: .end)
        }
    }

    private func markCommandPaletteOpenRequested(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        commandPaletteWindowStore.markOpenRequested(windowId, now: ProcessInfo.processInfo.systemUptime)
    }

    private func postCommandPaletteRequest(
        kind: CommandPaletteRequestKind,
        preferredWindow: NSWindow?,
        source: String,
        userInfo: [AnyHashable: Any]? = nil
    ) {
        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
        if let targetWindow,
           let context = contextForMainWindow(targetWindow) {
            _ = context.tabManager.setFocusedBrowserFocusModeActive(false, reason: "commandPaletteRequest.\(source)")
        }
        let markPending = kind.marksPending
        if markPending {
            markCommandPaletteOpenRequested(for: targetWindow)
        }
        NotificationCenter.default.post(
            name: Notification.Name(kind.notificationName),
            object: targetWindow,
            userInfo: userInfo
        )
#if DEBUG
        cmuxDebugLog(
            "shortcut.palette.request source=\(source) " +
            "target={\(debugWindowToken(targetWindow))} " +
            "pendingMarked=\(markPending ? 1 : 0)"
        )
#endif
    }

    func requestCommandPaletteCommands(preferredWindow: NSWindow? = nil, source: String = "api.commandPalette") {
        postCommandPaletteRequest(
            kind: .commands,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    func requestCommandPaletteSwitcher(preferredWindow: NSWindow? = nil, source: String = "api.commandPaletteSwitcher") {
        postCommandPaletteRequest(
            kind: .switcher,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    func requestAgentInbox(preferredWindow: NSWindow? = nil, source: String = "api.agentInbox") {
        guard CmuxFeatureFlags.shared.isAgentInboxQuickViewEnabled else { return }
        postCommandPaletteRequest(
            kind: .agentInbox,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    func requestCommandPaletteRenameTab(preferredWindow: NSWindow? = nil, source: String = "api.commandPaletteRenameTab") {
        postCommandPaletteRequest(
            kind: .renameTab,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    /// Opens the palette rename editor for one explicit object. Context menus
    /// use this when the object has no inline rename, so every rename edits in
    /// the same place instead of an app-modal alert.
    func requestCommandPaletteRename(
        _ target: CommandPaletteRenameTarget,
        preferredWindow: NSWindow? = nil,
        source: String = "api.commandPaletteRename"
    ) {
        postCommandPaletteRequest(
            kind: .rename,
            preferredWindow: preferredWindow,
            source: source,
            userInfo: target.userInfo
        )
    }

    func requestCommandPaletteRenameWorkspace(
        preferredWindow: NSWindow? = nil,
        source: String = "api.commandPaletteRenameWorkspace"
    ) {
        postCommandPaletteRequest(
            kind: .renameWorkspace,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    func requestCommandPaletteEditWorkspaceDescription(
        preferredWindow: NSWindow? = nil,
        source: String = "api.commandPaletteEditWorkspaceDescription"
    ) {
        postCommandPaletteRequest(
            kind: .editWorkspaceDescription,
            preferredWindow: preferredWindow,
            source: source
        )
    }

    private func clearCommandPalettePendingOpen(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        commandPaletteWindowStore.clearPendingOpen(windowId)
    }

    private func pruneExpiredCommandPalettePendingOpenStates(
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        let pruned = commandPaletteWindowStore.pruneExpiredPendingOpenStates(now: now)
#if DEBUG
        for outcome in pruned {
            switch outcome {
            case .missingTimestamp(let windowId):
                cmuxDebugLog("shortcut.palette.pendingPrune windowId=\(windowId.uuidString.prefix(8)) reason=missingTimestamp")
            case .stale(let windowId, let age):
                cmuxDebugLog(
                    "shortcut.palette.pendingPrune windowId=\(windowId.uuidString.prefix(8)) " +
                    "reason=stale ageMs=\(Int(age * 1000))"
                )
            }
        }
#else
        _ = pruned
#endif
    }

    private func isCommandPalettePendingOpen(for window: NSWindow) -> Bool {
        guard let windowId = mainWindowId(for: window) else { return false }
        pruneExpiredCommandPalettePendingOpenStates()
        return commandPaletteWindowStore.isPendingOpenRaw(windowId)
    }

    private func beginCommandPaletteEscapeSuppression(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        commandPaletteWindowStore.beginEscapeSuppression(windowId, now: ProcessInfo.processInfo.systemUptime)
    }

    private func endCommandPaletteEscapeSuppression(for window: NSWindow?) {
        guard let window,
              let windowId = mainWindowId(for: window) else { return }
        commandPaletteWindowStore.endEscapeSuppression(windowId)
    }

    private func shouldConsumeSuppressedEscape(event: NSEvent, window: NSWindow?) -> Bool {
        guard let window,
              let windowId = mainWindowId(for: window) else {
            return false
        }
        return commandPaletteWindowStore.shouldConsumeSuppressedEscape(
            windowId,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    private func recentCommandPaletteRequestAge(for window: NSWindow?) -> TimeInterval? {
        guard let window,
              let windowId = mainWindowId(for: window) else {
            return nil
        }
        return commandPaletteWindowStore.recentRequestAge(
            windowId,
            now: ProcessInfo.processInfo.systemUptime
        )
    }

    private func escapeSuppressionWindow(for event: NSEvent) -> NSWindow? {
        commandPaletteWindowForShortcutEvent(event) ?? event.window ?? shortcutRoutingActiveWindow
    }

    @discardableResult
    private func clearEscapeSuppressionForKeyUp(event: NSEvent, consumeIfSuppressed: Bool = false) -> Bool {
        guard event.type == .keyUp, event.keyCode == 53 else { return false }
        let suppressionWindow = escapeSuppressionWindow(for: event)
        let didConsume = consumeIfSuppressed && shouldConsumeSuppressedEscape(event: event, window: suppressionWindow)
        if let window = suppressionWindow {
            endCommandPaletteEscapeSuppression(for: window)
#if DEBUG
            cmuxDebugLog(
                "shortcut.escape suppressionClear target={\(debugWindowToken(window))} " +
                "keyUpConsumed=\(didConsume ? 1 : 0)"
            )
#endif
            return didConsume
        }
        commandPaletteWindowStore.clearAllEscapeSuppression()
#if DEBUG
        cmuxDebugLog("shortcut.escape suppressionClear target={nil} clearedAll=1 keyUpConsumed=\(didConsume ? 1 : 0)")
#endif
        return didConsume
    }

    func setCommandPaletteVisible(_ visible: Bool, for window: NSWindow) {
        guard let windowId = mainWindowId(for: window) else { return }
        if visible, let context = contextForMainWindow(window) {
            _ = context.tabManager.setFocusedBrowserFocusModeActive(false, reason: "commandPaletteVisible")
        }
        // Opening (false -> true) always resolves pending-open.
        // Closing (true -> false) also clears stale pending state.
        // Ignore repeated false updates so a stale sync cannot erase an in-flight open request.
        let update = commandPaletteWindowStore.setVisible(visible, for: windowId)
        postCommandPaletteVisibilityDidChangeIfNeeded(wasVisible: update.wasVisible, visible: visible, window: window, windowId: windowId)
#if DEBUG
        if update.retainedPending {
            cmuxDebugLog(
                "palette.visibility.retainPending " +
                "window={\(debugWindowToken(window))} visible=0 wasVisible=0 pending=1"
            )
        }
#endif
    }

    func isCommandPaletteVisible(windowId: UUID) -> Bool {
        commandPaletteWindowStore.isVisible(windowId)
    }

    func setCommandPaletteSelectionIndex(_ index: Int, for window: NSWindow) {
        guard let windowId = mainWindowId(for: window) else { return }
        commandPaletteWindowStore.setSelectionIndex(index, for: windowId)
    }

    func commandPaletteSelectionIndex(windowId: UUID) -> Int {
        commandPaletteWindowStore.selectionIndex(windowId)
    }

    func setCommandPaletteSnapshot(_ snapshot: CommandPaletteDebugSnapshot, for window: NSWindow) {
        guard let windowId = mainWindowId(for: window) else { return }
        commandPaletteWindowStore.setSnapshot(snapshot, for: windowId)
    }

    func commandPaletteSnapshot(windowId: UUID) -> CommandPaletteDebugSnapshot {
        commandPaletteWindowStore.snapshot(windowId)
    }

    func isCommandPaletteVisible(for window: NSWindow) -> Bool {
        guard let windowId = mainWindowId(for: window) else { return false }
        return commandPaletteWindowStore.isVisible(windowId)
    }

    func isCommandPaletteEffectivelyVisible(for window: NSWindow) -> Bool {
        isCommandPaletteEffectivelyVisible(in: window)
    }

    func shouldBlockFirstResponderChangeWhileCommandPaletteVisible(
        window: NSWindow,
        responder: NSResponder?
    ) -> Bool {
        guard isCommandPaletteVisible(for: window) else { return false }
        guard let responder else { return false }
        guard !isCommandPaletteResponder(responder) else { return false }
        return isFocusStealingResponderWhileCommandPaletteVisible(responder)
    }

    private func isCommandPaletteResponder(_ responder: NSResponder) -> Bool {
        if let textView = responder as? NSTextView, textView.isFieldEditor {
            if let delegateView = textView.delegate as? NSView {
                return isInsideCommandPaletteOverlay(delegateView)
            }
            // SwiftUI can attach a non-view delegate to TextField editors.
            // When command palette is visible, its search/rename editor is the
            // only expected field editor inside the main window.
            return true
        }
        if let view = responder as? NSView {
            return isInsideCommandPaletteOverlay(view)
        }
        return false
    }

    private func isFocusStealingResponderWhileCommandPaletteVisible(_ responder: NSResponder) -> Bool {
        responder.isCommandPaletteFocusStealingTerminalOrBrowser
    }

    private func isInsideCommandPaletteOverlay(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if candidate.identifier == commandPaletteOverlayContainerIdentifier {
                return true
            }
            current = candidate.superview
        }
        return false
    }

    private func keyRoutingOwnerView(for responder: NSResponder?) -> NSView? {
        guard let responder else { return nil }
        if let editor = responder as? NSTextView,
           editor.isFieldEditor {
            return cmuxFieldEditorOwnerView(editor) ?? editor
        }
        return responder as? NSView
    }

    private func responderHasViableKeyRoutingOwner(
        _ responder: NSResponder,
        in window: NSWindow
    ) -> Bool {
        if let ghosttyView = responder.cmuxStrictOwningGhosttyView() {
            if ghosttyView.window !== window {
                return false
            }
            if ghosttyView.isHiddenOrHasHiddenAncestor {
                return false
            }
            return ghosttyView === window.contentView || ghosttyView.superview != nil
        }

        guard let ownerView = keyRoutingOwnerView(for: responder) else {
            return false
        }

        if ownerView.window !== window {
            return false
        }

        if ownerView.isHiddenOrHasHiddenAncestor {
            return false
        }

        if ownerView !== window.contentView, ownerView.superview == nil {
            return false
        }

        return true
    }

    private func responderNeedsFocusedTerminalKeyRepair(
        _ responder: NSResponder?,
        in window: NSWindow,
        hostedView: GhosttySurfaceScrollView
    ) -> Bool {
        guard let responder else { return true }
        if isRightSidebarFocusResponder(responder, in: window) {
            return false
        }
        // Focus Sidebar hands the workspace list the keyboard on purpose.
        if let table = responder as? SidebarWorkspaceTableViewImpl, table.window === window {
            return false
        }
        return focusedTerminalKeyRepairNeeded(
            responderIsWindow: responder is NSWindow,
            responderHasViableKeyRoutingOwner: responderHasViableKeyRoutingOwner(responder, in: window),
            responderMatchesPreferredKeyboardFocus: hostedView.responderMatchesPreferredKeyboardFocus(responder)
        )
    }

    @discardableResult
    func repairFocusedTerminalKeyboardRoutingIfNeeded(
        window: NSWindow,
        event: NSEvent,
        firstResponderOverride: NSResponder?
    ) -> Bool {
        guard event.type == .keyDown else { return false }
        let normalizedFlags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard isMainTerminalWindow(window) else { return false }
        guard window.attachedSheet == nil else { return false }
        guard !isCommandPaletteEffectivelyVisible(in: window) else { return false }
        let firstResponder = firstResponderOverride ?? window.firstResponder
        // If the active first responder is owned by a non-terminal interaction surface,
        // never re-route the keystroke to the terminal. Symmetric with
        // applyFirstResponderIfNeeded's foreign focus guard.
        if let firstResponder,
           shouldRespectForeignFirstResponder(firstResponder, in: window, isRightSidebarOwner: {
               isRightSidebarFocusResponder($0, in: window)
           }) {
            return false
        }
        guard let context = contextForMainWindow(window) ?? contextForMainTerminalWindow(window),
              let workspace = context.tabManager.selectedWorkspace,
              let inputTarget = workspace.focusedTerminalInputTarget() else { return false }
        let (panelId, terminalPanel) = inputTarget
        if normalizedFlags.contains(.command) {
            let responderHasViableOwner = firstResponder.map { responderHasViableKeyRoutingOwner($0, in: window) } ?? false
            let responderMatchesInputTarget = firstResponder.map {
                terminalPanel.hostedView.responderMatchesPreferredKeyboardFocus($0)
            } ?? false
            let commandEquivalentNeedsRepair = shouldRepairFocusedTerminalCommandEquivalentInputs(
                flags: normalizedFlags,
                responderIsWindow: firstResponder is NSWindow,
                responderHasViableKeyRoutingOwner: responderHasViableOwner,
                responderMatchesPreferredKeyboardFocus: responderMatchesInputTarget
            )
            guard commandEquivalentNeedsRepair else { return false }
        } else {
            guard responderNeedsFocusedTerminalKeyRepair(
                firstResponder,
                in: window,
                hostedView: terminalPanel.hostedView
            ) else { return false }
        }

#if DEBUG
        let before = firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let target = terminalPanel.hostedView.preferredPanelFocusIntentForActivation()
        let targetLabel: String = {
            switch target {
            case .surface:
                return "surface"
            case .findField:
                return "searchField"
            case .textBoxInput:
                return "textBoxInput"
            }
        }()
        let mode = normalizedFlags.contains(.command) ? "command" : "plain"
        cmuxDebugLog(
            "focus.keyRepair attempt window=\(ObjectIdentifier(window)) " +
            "workspace=\(String(workspace.id.uuidString.prefix(5))) " +
            "panel=\(String(panelId.uuidString.prefix(5))) " +
            "mode=\(mode) " +
            "target=\(targetLabel) " +
            "fr=\(before) keyCode=\(event.keyCode) mods=\(event.modifierFlags.rawValue)"
        )
        debugFocusedTerminalKeyRepairObserverForTesting?(window, event, firstResponder)
#endif

        terminalPanel.hostedView.ensureFocus(for: workspace.id, surfaceId: panelId)

        // The selected Cloud pane owns input before SwiftUI mounts its portal.
        // AppKit cannot make that view first responder yet; dispatch to the
        // same view's normal key path (including its bounded cold-runtime
        // queue) instead of losing the key at the window responder. Keep
        // command equivalents and other text-entry owners on their usual path.
        if !normalizedFlags.contains(.command),
           terminalPanel.surface.ioMode == .manualMirror,
           terminalPanel.hostedView.surfaceView.window !== window,
           case .surface = terminalPanel.hostedView.preferredPanelFocusIntentForActivation() {
            captureCloudMountKeyRelease(window: window, event: event, view: terminalPanel.hostedView.surfaceView)
            terminalPanel.hostedView.surfaceView.keyDown(with: event)
            return true
        }

#if DEBUG
        let after = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        cmuxDebugLog(
            "focus.keyRepair result window=\(ObjectIdentifier(window)) " +
            "panel=\(String(panelId.uuidString.prefix(5))) " +
            "isSurfaceResponder=\(terminalPanel.hostedView.isSurfaceViewFirstResponder() ? 1 : 0) " +
            "fr=\(after)"
        )
#endif
        return false
    }

    func locateSurface(surfaceId: UUID) -> (windowId: UUID, workspaceId: UUID, tabManager: TabManager)? {
        for ctx in mainWindowContexts.values {
            for ws in ctx.tabManager.tabs {
                if ws.surfaceOwnershipTarget(for: surfaceId) != nil {
                    return (ctx.windowId, ws.id, ctx.tabManager)
                }
            }
        }
        for route in recoverableMainWindowRoutes() {
            guard let manager = route.tabManager else { continue }
            for ws in manager.tabs {
                if ws.surfaceOwnershipTarget(for: surfaceId) != nil {
                    return (route.windowId, ws.id, manager)
                }
            }
        }
        return nil
    }

    /// Resolve the workspace that currently owns a panel/surface ID.
    /// Prefer the provided workspace when available, then fall back to global lookup.
    func workspaceContainingPanel(
        panelId: UUID,
        preferredWorkspaceId: UUID? = nil
    ) -> (workspace: Workspace, tabManager: TabManager)? {
        if let preferredWorkspaceId,
           let manager = tabManagerFor(tabId: preferredWorkspaceId),
           let workspace = manager.workspacesById[preferredWorkspaceId],
           workspace.surfaceOwnershipTarget(for: panelId) != nil {
            return (workspace, manager)
        }

        if let located = locateSurface(surfaceId: panelId),
           let workspace = located.tabManager.workspacesById[located.workspaceId],
           workspace.surfaceOwnershipTarget(for: panelId) != nil {
            return (workspace, located.tabManager)
        }

        if let preferredWorkspaceId,
           let manager = tabManagerFor(tabId: preferredWorkspaceId) ?? tabManager,
           let workspace = manager.workspacesById[preferredWorkspaceId],
           workspace.surfaceOwnershipTarget(for: panelId) != nil {
            return (workspace, manager)
        }

        if let manager = tabManager,
           let workspace = manager.tabs.first(where: {
               $0.surfaceOwnershipTarget(for: panelId) != nil
           }) {
            return (workspace, manager)
        }

        return nil
    }

    func locateGhosttySurface(_ surface: ghostty_surface_t?) -> (windowId: UUID, workspaceId: UUID, panelId: UUID, tabManager: TabManager)? {
        guard let surface else { return nil }
        for ctx in mainWindowContexts.values {
            for ws in ctx.tabManager.tabs {
                for (panelId, panel) in ws.panels {
                    guard let terminal = panel as? TerminalPanel else { continue }
                    if terminal.surface.surface == surface {
                        return (ctx.windowId, ws.id, panelId, ctx.tabManager)
                    }
                }
            }
        }
        for route in recoverableMainWindowRoutes() {
            guard let manager = route.tabManager else { continue }
            for ws in manager.tabs {
                for (panelId, panel) in ws.panels {
                    guard let terminal = panel as? TerminalPanel else { continue }
                    if terminal.surface.surface == surface {
                        return (route.windowId, ws.id, panelId, manager)
                    }
                }
            }
        }
        return nil
    }

    func focusMainWindow(windowId: UUID) -> Bool {
        guard let window = mainWindowRouteSnapshot(windowId: windowId)?.window else { return false }
        let didFocus = mainWindowVisibilityController.focus(window, reason: .focusMainWindow)
        if didFocus {
            publishCmuxWindowLifecycle(name: "window.focused", windowId: windowId, origin: "focus_request")
        }
        return didFocus
    }

    /// Resizes a main window, keeping its top-left corner fixed: a height change grows or
    /// shrinks downward, a width change rightward. The dimensions set and returned are
    /// the window FRAME size (title bar and chrome included), not the content
    /// rect. Passing nil for both dimensions reads the frame without changing it.
    ///
    /// A height change is the input to the terminal's no-reflow resize path, and
    /// nothing else in the debug surface can produce one: splits change the
    /// layout inside a fixed window, and driving the real window from a script
    /// needs Accessibility permission the automation host does not have. Tests
    /// for resize behavior have to be able to say "make this window shorter".
    func resizeMainWindow(windowId: UUID, width: CGFloat?, height: CGFloat?) -> CGSize? {
        guard let window = windowForMainWindowId(windowId) else { return nil }
        // Both dimensions nil is a read. setFrame is still a mutation even when the frame is
        // unchanged -- it posts the frame-change notifications observers act on -- so the
        // read path must not call it.
        guard width != nil || height != nil else { return window.frame.size }
        var frame = window.frame
        let top = frame.maxY
        // AppKit does not apply minSize to setFrame, only to interactive resizing, so a
        // caller asking for 1x1 would otherwise get it. Clamp to the same floor a person
        // dragging the frame would hit.
        if let width { frame.size.width = max(width, window.minSize.width) }
        if let height { frame.size.height = max(height, window.minSize.height) }
        frame.origin.y = top - frame.size.height
        window.setFrame(frame, display: true)
        return window.frame.size
    }

    func closeMainWindow(windowId: UUID, recordHistory: Bool = true) -> Bool {
        let didClose: Bool
        if let window = mainWindowForClose(windowId: windowId) {
            if !recordHistory {
                closedWindowHistorySuppressedWindowIds.insert(windowId)
            }
            didClose = closeMainWindowWithoutInteractiveVeto(window)
        } else {
            // A recoverable SwiftUI route may intentionally be windowless while
            // its manager remains the authoritative owner. The shared commit
            // transaction already supports `window == nil`; use it rather than
            // stranding a last workspace behind an NSWindow requirement.
            guard let route = recoverableMainWindowRoute(windowId: windowId),
                  route.window == nil,
                  let manager = route.tabManager,
                  // A stable AppKit identifier is only a lookup hint. When a
                  // windowless owner collides with an unrelated live window
                  // carrying the same identifier, closing by UUID must fail
                  // closed rather than finalizing the owner's manager.
                  !NSApp.windows.contains(where: {
                      mainWindowId(from: $0) == windowId
                  }) else {
                return false
            }
            if !recordHistory {
                closedWindowHistorySuppressedWindowIds.insert(windowId)
            }
            didClose = commitMainWindowClose(
                windowId: windowId,
                tabManager: manager,
                context: nil,
                window: nil
            )
        }
        if !didClose, !recordHistory {
            closedWindowHistorySuppressedWindowIds.remove(windowId)
        }
        return didClose
    }

    func discardMainWindowWithoutClosedHistory(windowId: UUID) {
        guard let window = mainWindowForClose(windowId: windowId) else { return }
        closedWindowHistorySuppressedWindowIds.insert(windowId)
        if !closeMainWindowWithoutInteractiveVeto(window) {
            closedWindowHistorySuppressedWindowIds.remove(windowId)
        }
    }

    private func confirmCloseMainWindow(
        _ window: NSWindow,
        warningDefaults: UserDefaults,
        dontAskAgain: CloseWarningKinds
    ) -> Bool {
#if DEBUG
        if let debugCloseMainWindowConfirmationHandler {
            let accepted = debugCloseMainWindowConfirmationHandler(window)
            if debugCloseMainWindowDontAskAgainHandler?(dontAskAgain) == true {
                CloseTabWarningStore(defaults: warningDefaults).disableWarnings(dontAskAgain)
            }
            return accepted
        }
#endif

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "dialog.closeWindow.title", defaultValue: "Close window?")
        alert.informativeText = String(
            localized: "dialog.closeWindow.message",
            defaultValue: "This will close the current window and all of its workspaces."
        )
        alert.addButton(withTitle: String(localized: "common.close", defaultValue: "Close"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))

        let alertWindow = alert.window
        if let closeButton = alert.buttons.first {
            alertWindow.defaultButtonCell = closeButton.cell as? NSButtonCell
            alertWindow.initialFirstResponder = closeButton
            DispatchQueue.main.async {
                _ = alertWindow.makeFirstResponder(closeButton)
            }
        }

        CloseDontAskAgainCheckbox.add(to: alert, offering: dontAskAgain)
        let accepted = alert.runModal() == .alertFirstButtonReturn
        CloseDontAskAgainCheckbox.apply(from: alert, offering: dontAskAgain, defaults: warningDefaults)
        return accepted
    }

    @discardableResult
    func closeWindowWithConfirmation(_ window: NSWindow) -> Bool {
        guard isMainTerminalWindow(window) else {
            window.performClose(nil)
            return true
        }
        // Ask only when something would be lost, counting the window Dock that
        // closes with the window. A close that skips the dialog is not
        // preconfirmed, so the last-window quit policy still applies. Without a
        // context there is no way to tell, so only the setting decides.
        let shouldConfirm: Bool
        var dontAskAgain: CloseWarningKinds = .window
        let warningDefaults: UserDefaults
        if let context = mainWindowContext(forExactWindowIdentity: window) {
            warningDefaults = context.tabManager.closeTabWarningDefaults
            let windowDockNeedsConfirmation = context.existingWindowDock()?.needsConfirmClose() == true
            shouldConfirm = context.tabManager.shouldConfirmWindowClose(
                windowDockNeedsConfirmation: windowDockNeedsConfirmation
            )
            if windowDockNeedsConfirmation
                || context.tabManager.tabs.contains(where: {
                    context.tabManager.workspaceNeedsConfirmClose($0)
                }) {
                dontAskAgain.insert(.safety)
            }
        } else {
            warningDefaults = .standard
            shouldConfirm = CloseTabWarningStore(defaults: warningDefaults).warnsBeforeClosingWindow
        }
        guard shouldConfirm else {
            window.performClose(nil)
            return true
        }
        guard confirmCloseMainWindow(
            window,
            warningDefaults: warningDefaults,
            dontAskAgain: dontAskAgain
        ) else { return true }
        performPreconfirmedMainWindowClose(window)
        return true
    }

    /// Closes a main window whose close the user already confirmed. The
    /// window-should-close path still applies its last-window policy, but it
    /// does not ask the user a second time.
    func performPreconfirmedMainWindowClose(_ window: NSWindow) {
        withPreconfirmedMainWindowClose(window) {
            window.performClose(nil)
        }
    }

    private func withPreconfirmedMainWindowClose(_ window: NSWindow?, _ body: () -> Void) {
        guard let window else {
            body()
            return
        }
        let key = ObjectIdentifier(window)
        let inserted = preconfirmedMainWindowCloses.insert(key).inserted
        defer {
            if inserted { preconfirmedMainWindowCloses.remove(key) }
        }
        body()
    }

    private func isMainWindowClosePreconfirmed(_ window: NSWindow) -> Bool {
        preconfirmedMainWindowCloses.contains(ObjectIdentifier(window))
    }

    private func orderedMainWindowSummaries(referenceWindowId: UUID?) -> [MainWindowSummary] {
        let summaries = listMainWindowSummaries()
        return summaries.sorted { lhs, rhs in
            let lhsIsReference = lhs.windowId == referenceWindowId
            let rhsIsReference = rhs.windowId == referenceWindowId
            if lhsIsReference != rhsIsReference { return lhsIsReference }
            if lhs.isKeyWindow != rhs.isKeyWindow { return lhs.isKeyWindow }
            if lhs.isVisible != rhs.isVisible { return lhs.isVisible }
            return lhs.windowId.uuidString < rhs.windowId.uuidString
        }
    }

    private func windowLabelsById(orderedSummaries: [MainWindowSummary], referenceWindowId: UUID?) -> [UUID: String] {
        var labels: [UUID: String] = [:]
        for (index, summary) in orderedSummaries.enumerated() {
            if summary.windowId == referenceWindowId {
                labels[summary.windowId] = String(localized: "menu.currentWindow", defaultValue: "Current Window")
            } else {
                let number = index + 1
                labels[summary.windowId] = String(localized: "menu.windowNumber", defaultValue: "Window \(number)")
            }
        }
        return labels
    }

    private func workspaceDisplayName(_ workspace: Workspace) -> String {
        let trimmed = workspace.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "workspace.displayName.fallback", defaultValue: "Workspace") : trimmed
    }

    func rollbackDetachedSurface(
        _ detached: Workspace.DetachedSurfaceTransfer,
        to workspace: Workspace,
        sourcePane: PaneID?,
        sourceIndex: Int?,
        focus: Bool
    ) {
        let rollbackPane = sourcePane.flatMap { pane in
            workspace.bonsplitController.allPaneIds.first(where: { $0 == pane })
        } ?? workspace.bonsplitController.focusedPaneId
            ?? workspace.bonsplitController.allPaneIds.first
        guard let rollbackPane else { return }
        _ = workspace.attachDetachedSurface(
            detached,
            inPane: rollbackPane,
            atIndex: sourceIndex,
            focus: focus
        )
    }

    func cleanupEmptySourceWorkspaceAfterSurfaceMove(
        sourceWorkspace: Workspace,
        sourceManager: TabManager,
        sourceWindowId: UUID
    ) {
        guard sourceWorkspace.panels.isEmpty else { return }
        guard sourceManager.tabs.contains(where: { $0.id == sourceWorkspace.id }) else { return }

        if sourceManager.tabs.count > 1 {
            sourceManager.closeWorkspace(sourceWorkspace, recordHistory: false)
        } else {
            _ = closeMainWindow(windowId: sourceWindowId, recordHistory: false)
        }
    }

    func reassertCrossWindowSurfaceMoveFocusIfNeeded(
        destinationWindowId: UUID,
        sourceWindowId: UUID,
        destinationWorkspaceId: UUID,
        destinationPanelId: UUID,
        destinationManager: TabManager
    ) {
        let reassert: () -> Void = { [weak self, weak destinationManager] in
            guard let self, let destinationManager else { return }
            guard let workspace = destinationManager.tabs.first(where: { $0.id == destinationWorkspaceId }),
                  workspace.panels[destinationPanelId] != nil else {
                return
            }
            guard let destinationWindow = self.mainWindow(for: destinationWindowId) else { return }
            guard let keyWindow = NSApp.keyWindow,
                  let keyWindowId = self.mainWindowId(for: keyWindow),
                  keyWindowId == sourceWindowId,
                  keyWindow !== destinationWindow else {
                return
            }

            self.bringToFront(destinationWindow)
            destinationManager.focusTab(
                destinationWorkspaceId,
                surfaceId: destinationPanelId,
                suppressFlash: true
            )
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05, execute: reassert)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.16, execute: reassert)
    }

    func resolvedWindow(for context: MainWindowContext) -> NSWindow? {
        if let window = context.window {
            return window
        }
        guard let window = windowForMainWindowId(context.windowId) else {
            return nil
        }
        guard reindexMainWindowContextIfNeeded(context, for: window) else {
            return nil
        }
        return window
    }

    func mainWindowId(from window: NSWindow) -> UUID? {
        guard let raw = window.identifier?.rawValue else { return nil }
        let prefix = "cmux.main."
        guard raw.hasPrefix(prefix) else { return nil }
        let suffix = String(raw.dropFirst(prefix.count))
        return UUID(uuidString: suffix)
    }

    @discardableResult
    private func reindexMainWindowContextIfNeeded(
        _ context: MainWindowContext,
        for window: NSWindow
    ) -> Bool {
        let desiredKey = ObjectIdentifier(window)
        if mainWindowLifecycleCoordinator.registeredContext(for: desiredKey) === context {
            context.window = window
            return true
        }

        if let conflicting = mainWindowLifecycleCoordinator.registeredContext(for: desiredKey),
           conflicting !== context {
            context.window = window
            return false
        }

        guard mainWindowLifecycleCoordinator.reindex(context, lookupKey: desiredKey) else {
            return false
        }
        context.window = window
        notifyMainWindowContextsDidChange()
        return true
    }

    private func repairMismatchedMainWindowContextIndex() {
        var seenContexts = Set<ObjectIdentifier>()
        let contexts = mainWindowContexts.values.filter { context in
            seenContexts.insert(ObjectIdentifier(context)).inserted
        }
        var repaired: [ObjectIdentifier: MainWindowContext] = [:]
        var indexedContextIds = Set<ObjectIdentifier>()

        // Exact live window identities get their canonical keys first.
        for context in contexts {
            guard let window = context.window else { continue }
            let key = ObjectIdentifier(window)
            guard repaired[key] == nil else { continue }
            repaired[key] = context
            indexedContextIds.insert(ObjectIdentifier(context))
        }

        // A windowless context still owns its manager and window ID. Keep it
        // indexed under its own live identity so an old NSWindow address can
        // never become authority if AppKit later reuses that address.
        for context in contexts
        where !indexedContextIds.contains(ObjectIdentifier(context)) {
            repaired[ObjectIdentifier(context)] = context
        }

        mainWindowLifecycleCoordinator.replaceRegisteredContextLookups(repaired)
        notifyMainWindowContextsDidChange()
    }

    private func mainWindowContext(forExactWindowIdentity window: NSWindow) -> MainWindowContext? {
        let key = ObjectIdentifier(window)
        if let indexedContext = mainWindowContexts[key] {
            if indexedContext.window === window {
                return indexedContext
            }
            repairMismatchedMainWindowContextIndex()
        }

        guard let exactContext = mainWindowContexts.values.first(where: { $0.window === window }),
              reindexMainWindowContextIfNeeded(exactContext, for: window) else {
            return nil
        }
        return exactContext
    }

    func contextForMainTerminalWindow(_ window: NSWindow, reindex: Bool = true) -> MainWindowContext? {
        guard isMainTerminalWindow(window) else { return nil }

        if let context = mainWindowContext(forExactWindowIdentity: window) {
            return context
        }

        if let windowId = mainWindowId(from: window),
           let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }) {
            if reindex {
                guard reindexMainWindowContextIfNeeded(context, for: window) else {
                    return nil
                }
            } else {
                guard context.window === window else { return nil }
            }
            return context
        }

        let windowNumber = window.windowNumber
        if windowNumber >= 0,
           let context = mainWindowContexts.values.first(where: { candidate in
               let candidateWindow = candidate.window ?? windowForMainWindowId(candidate.windowId)
               return candidateWindow?.windowNumber == windowNumber
           }) {
            if reindex {
                guard reindexMainWindowContextIfNeeded(context, for: window) else {
                    return nil
                }
            } else {
                guard context.window === window else { return nil }
            }
            return context
        }

        return nil
    }
    private func unregisterMainWindowContext(for window: NSWindow) -> MainWindowContext? {
        guard let removed = contextForMainTerminalWindow(window, reindex: false) else { return nil }
        guard transitionMainWindowContextToClosing(removed, window: window) else { return nil }
        saveWorkspaceActionTasks.removeValue(forKey: removed.windowId)?.cancel()
        // A closing window cannot leave a switch transaction holding renderer
        // protection or frame-notification demand after its context is retired.
        removed.tabManager.workspaceSwitchCoordinator.cancel()
        removed.teardownWindowDock()
        removeMobileWorkspaceListObserverIfUnused(for: removed.tabManager)
        notifyMainWindowContextsDidChange()
        return removed
    }

    // Internal (not private): see notifyMainWindowContextsDidChange.
    func discardOrphanedMainWindowContext(_ context: MainWindowContext, allowWindowlessFallback: Bool = false) {
        context.tabManager.workspaceSwitchCoordinator.cancel()
        guard transitionMainWindowContextToOrphaned(context) else { return }
        removeMobileWorkspaceListObserverIfUnused(for: context.tabManager)
        notifyMainWindowContextsDidChange()

        if tabManager === context.tabManager {
            activateMainWindowContext(Array(mainWindowContexts.values).first { resolvedWindow(for: $0) != nil } ?? (allowWindowlessFallback ? mainWindowContexts.values.first : nil))
        }
    }

    private func pruneWindowlessMainWindowContexts() {
        for context in Array(mainWindowContexts.values) where resolvedWindow(for: context) == nil {
            discardOrphanedMainWindowContext(context)
        }
    }

    @discardableResult
    private func pruneWindowlessActiveMainWindowContext() -> Bool {
        guard let activeManager = tabManager,
              let activeContext = mainWindowContext(for: activeManager),
              resolvedWindow(for: activeContext) == nil else { return false }
        discardOrphanedMainWindowContext(activeContext)
        return true
    }

    private func mainWindowId(for window: NSWindow) -> UUID? {
        if let context = mainWindowContexts[ObjectIdentifier(window)] {
            return context.windowId
        }
        guard let rawIdentifier = window.identifier?.rawValue,
              rawIdentifier.hasPrefix("cmux.main.") else { return nil }
        let idPart = String(rawIdentifier.dropFirst("cmux.main.".count))
        return UUID(uuidString: idPart)
    }

    private func commandPaletteOverlayContainer(in window: NSWindow) -> NSView? {
        guard let searchRoot = window.contentView?.superview ?? window.contentView else { return nil }
        var stack: [NSView] = [searchRoot]
        while let candidate = stack.popLast() {
            if candidate.identifier == commandPaletteOverlayContainerIdentifier {
                return candidate
            }
            stack.append(contentsOf: candidate.subviews)
        }
        return nil
    }

    private func isCommandPaletteOverlayPresented(in window: NSWindow) -> Bool {
        guard let container = commandPaletteOverlayContainer(in: window) else { return false }
        return !container.isHidden && container.alphaValue > 0.001
    }

    private func isCommandPaletteResponderActive(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if let textView = responder as? NSTextView,
           textView.isFieldEditor,
           !(textView.delegate is NSView) {
            // Field-editor delegates can be non-view responders. Confirm the overlay is
            // mounted and visible to avoid treating unrelated editors as palette input.
            return isCommandPaletteOverlayPresented(in: window)
        }
        return isCommandPaletteResponder(responder)
    }

    private func isCommandPaletteMultilineTextResponderActive(in window: NSWindow) -> Bool {
        guard let textView = window.firstResponder as? NSTextView,
              !textView.isFieldEditor else {
            return false
        }
        return isCommandPaletteResponder(textView)
    }

    private func commandPaletteMarkedTextInput(in window: NSWindow) -> NSTextView? {
        if let textView = window.firstResponder as? NSTextView,
           isCommandPaletteResponder(textView),
           textView.hasMarkedText() {
            return textView
        }

        if let textField = window.firstResponder as? NSTextField,
           let editor = textField.currentEditor() as? NSTextView,
           isCommandPaletteResponder(editor),
           editor.hasMarkedText() {
            return editor
        }

        return nil
    }

    private func isCommandPaletteEffectivelyVisible(in window: NSWindow) -> Bool {
        isCommandPaletteVisible(for: window)
            || isCommandPalettePendingOpen(for: window)
            || isCommandPaletteOverlayPresented(in: window)
            || isCommandPaletteResponderActive(in: window)
    }

    private func activeCommandPaletteWindow() -> NSWindow? {
        pruneExpiredCommandPalettePendingOpenStates()
        if let keyWindow = shortcutRoutingKeyWindow,
           isMainTerminalWindow(keyWindow),
           isCommandPaletteEffectivelyVisible(in: keyWindow) {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow,
           isMainTerminalWindow(mainWindow),
           isCommandPaletteEffectivelyVisible(in: mainWindow) {
            return mainWindow
        }
        if let orderedWindow = NSApp.orderedWindows.first(where: { window in
            isMainTerminalWindow(window) && isCommandPaletteEffectivelyVisible(in: window)
        }) {
            return orderedWindow
        }
        if let visibleWindowId = commandPaletteWindowStore.firstVisibleWindowId() {
            return windowForMainWindowId(visibleWindowId)
        }
        if let pendingWindowId = commandPaletteWindowStore.firstPendingOpenWindowId() {
            return windowForMainWindowId(pendingWindowId)
        }
        return nil
    }

    func commandPaletteWindowForShortcutEvent(_ event: NSEvent) -> NSWindow? {
        if let scopedWindow = mainWindowForShortcutEvent(event) {
            return scopedWindow
        }
        return activeCommandPaletteWindow()
    }

    /// Opens the diff viewer for the focused workspace of `tabManager` by spawning the
    /// bundled `cmux diff` CLI. This is the single shared diff-open path: both the
    /// command-palette entries and the Open Diff Viewer keyboard shortcut funnel through
    /// here so neither duplicates diff-open logic. Returns `false` (caller beeps) when
    /// there is no focused workspace or the bundled CLI is missing.
    @discardableResult
    func openDiffViewerForFocusedWorkspace(for tabManager: TabManager?) -> Bool {
        openDiffViewerForFocusedWorkspace(for: tabManager, preferAgentContext: true)
    }

    @discardableResult
    func openDirectoryDiffViewerForFocusedWorkspace(for tabManager: TabManager?) -> Bool {
        openDiffViewerForFocusedWorkspace(for: tabManager, preferAgentContext: false)
    }

    @discardableResult
    private func openDiffViewerForFocusedWorkspace(
        for tabManager: TabManager?,
        preferAgentContext: Bool
    ) -> Bool {
#if DEBUG
        if let debugOpenDiffViewerHandler {
            debugOpenDiffViewerHandler()
            return true
        }
#endif
        guard let workspace = tabManager?.selectedWorkspace,
              let cliURL = Bundle.main.resourceURL?.appendingPathComponent("bin/cmux"),
              FileManager.default.isExecutableFile(atPath: cliURL.path) else {
            return false
        }
        let socketPath = TerminalController.shared.activeSocketPath(
            preferredPath: SocketControlSettings.socketPath()
        )
        let fallbackCwd = workspace.resolvedWorkingDirectory()
            ?? FileManager.default.homeDirectoryForCurrentUser.path
        if preferAgentContext,
           let surfaceId = workspace.focusedPanelId,
           let snapshot = SharedLiveAgentIndex.shared.snapshot(workspaceId: workspace.id, panelId: surfaceId),
           let sessionId = Self.normalizedOpenDiffViewerSessionId(snapshot.sessionId) {
            let snapshotWorkingDirectory = Self.normalizedOpenDiffViewerPath(
                snapshot.workingDirectory ?? snapshot.launchCommand?.workingDirectory
            )
            let storeURL = Self.agentTurnDiffBaselineStoreURL()
            let workspaceId = workspace.id
            let originWindowId = tabManager.flatMap { manager in
                mainWindowContexts.values.first { $0.tabManager === manager }?.windowId
            }
            let taskKey = Self.openDiffViewerAgentContextTaskKey(
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                sessionId: sessionId
            )
            let request = OpenDiffViewerAgentContextRequest(
                cliURL: cliURL,
                socketPath: socketPath,
                fallbackCwd: fallbackCwd,
                snapshotWorkingDirectory: snapshotWorkingDirectory,
                storeURL: storeURL,
                workspaceId: workspaceId,
                surfaceId: surfaceId,
                sessionId: sessionId,
                originWindowId: originWindowId
            )
            if openDiffViewerAgentContextTasks[taskKey] != nil {
                openDiffViewerAgentContextPendingRequests[taskKey] = request
            } else {
                startOpenDiffViewerAgentContextTask(request, taskKey: taskKey)
            }
            return true
        }
        let agentDiffContext = preferAgentContext ? focusedAgentWorkingDirectoryContext(for: workspace) : nil
        return launchDiffViewerProcess(
            cliURL: cliURL,
            socketPath: socketPath,
            cwd: agentDiffContext?.cwd ?? fallbackCwd,
            workspaceId: workspace.id,
            surfaceId: workspace.focusedPanelId,
            useLastTurnSource: false,
            sessionId: agentDiffContext?.sessionId
        )
    }

    private func focusedAgentWorkingDirectoryContext(for workspace: Workspace) -> (cwd: String, sessionId: String?)? {
        guard let surfaceId = workspace.focusedPanelId else { return nil }
        guard let snapshot = SharedLiveAgentIndex.shared.snapshot(workspaceId: workspace.id, panelId: surfaceId) else {
            return nil
        }
        let sessionId = Self.normalizedOpenDiffViewerSessionId(snapshot.sessionId)
        if let workingDirectory = Self.normalizedOpenDiffViewerPath(
            snapshot.workingDirectory ?? snapshot.launchCommand?.workingDirectory
           ) {
            return (cwd: workingDirectory, sessionId: sessionId)
        }
        return nil
    }

    @discardableResult
    func launchDiffViewerProcess(
        cliURL: URL,
        socketPath: String,
        cwd: String,
        workspaceId: UUID,
        surfaceId: UUID?,
        useLastTurnSource: Bool,
        sessionId: String?,
        focus: Bool = true
    ) -> Bool {
        let process = Process()
        process.executableURL = cliURL
        var arguments = [
            "--socket", socketPath,
            "diff",
            useLastTurnSource ? "--last-turn" : "--unstaged",
            "--cwd", cwd,
            "--workspace", workspaceId.uuidString,
            "--focus", focus ? "true" : "false",
        ]
        if let surfaceId {
            arguments.append(contentsOf: ["--surface", surfaceId.uuidString])
        }
        if useLastTurnSource, let sessionId {
            arguments.append(contentsOf: ["--session", sessionId])
        }
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["CMUX_SOCKET_PATH"] = socketPath
        environment["CMUX_BUNDLED_CLI_PATH"] = cliURL.path
        environment["CMUX_WORKSPACE_ID"] = workspaceId.uuidString
        if let surfaceId {
            environment["CMUX_SURFACE_ID"] = surfaceId.uuidString
        }
        environment.removeValue(forKey: "CMUX_SOCKET")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        let outputCollector = ProcessOutputCollector(stdout: stdoutPipe, stderr: stderrPipe)
        outputCollector.start()
        process.terminationHandler = { terminatedProcess in
            let output = outputCollector.finish()
            let processIdentifier = terminatedProcess.processIdentifier
            let terminationStatus = terminatedProcess.terminationStatus
            Task { @MainActor in
                AppDelegate.shared?.diffViewerProcesses.removeValue(forKey: processIdentifier)
                guard terminationStatus != 0 else { return }
#if DEBUG
                // Log only non-sensitive metadata: the child's stdout/stderr can echo
                // repo paths and file contents, so report a byte count, not the text.
                cmuxDebugLog("openDiffViewer exited status=\(terminationStatus) outputBytes=\(output.utf8.count)")
#endif
                NSSound.beep()
            }
        }

        do {
            try process.run()
            let processIdentifier = process.processIdentifier
            diffViewerProcesses[processIdentifier] = process
            if !process.isRunning {
                diffViewerProcesses.removeValue(forKey: processIdentifier)
            }
#if DEBUG
            cmuxDebugLog("openDiffViewer pid=\(process.processIdentifier)")
#endif
            return true
        } catch {
            outputCollector.cancel()
#if DEBUG
            cmuxDebugLog("openDiffViewer failed errorType=\(type(of: error))")
#endif
            return false
        }
    }

    func allMainWindowTabManagersForDebug() -> [TabManager] {
        Array(mainWindowContexts.values).compactMap { context in
            resolvedWindow(for: context) == nil ? nil : context.tabManager
        }
    }
#if DEBUG
    private func debugManagerToken(_ manager: TabManager?) -> String {
        guard let manager else { return "nil" }
        return String(describing: Unmanaged.passUnretained(manager).toOpaque())
    }

    private func debugWindowToken(_ window: NSWindow?) -> String {
        guard let window else { return "nil" }
        let id = mainWindowId(for: window).map { String($0.uuidString.prefix(8)) } ?? "none"
        let ident = window.identifier?.rawValue ?? "nil"
        let shortIdent: String
        if ident.count > 120 {
            shortIdent = String(ident.prefix(120)) + "..."
        } else {
            shortIdent = ident
        }
        return "num=\(window.windowNumber) id=\(id) ident=\(shortIdent) key=\(window.isKeyWindow ? 1 : 0) main=\(window.isMainWindow ? 1 : 0)"
    }

    private func debugContextToken(_ context: MainWindowContext?) -> String {
        guard let context else { return "nil" }
        let selected = context.tabManager.selectedTabId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        let hasWindow = (context.window != nil || windowForMainWindowId(context.windowId) != nil) ? 1 : 0
        return "id=\(String(context.windowId.uuidString.prefix(8))) mgr=\(debugManagerToken(context.tabManager)) tabs=\(context.tabManager.tabs.count) selected=\(selected) hasWindow=\(hasWindow)"
    }

    private func debugShortcutRouteSnapshot(event: NSEvent? = nil) -> String {
        let activeManager = tabManager
        let activeWindowId = activeManager.flatMap { windowId(for: $0) }.map { String($0.uuidString.prefix(8)) } ?? "nil"
        let selectedWorkspace = activeManager?.selectedTabId.map { String($0.uuidString.prefix(5)) } ?? "nil"

        let contexts = mainWindowContexts.values
            .map { context in
                let marker = (activeManager != nil && context.tabManager === activeManager) ? "*" : "-"
                let window = context.window ?? windowForMainWindowId(context.windowId)
                let selected = context.tabManager.selectedTabId.map { String($0.uuidString.prefix(5)) } ?? "nil"
                return "\(marker)\(String(context.windowId.uuidString.prefix(8))){mgr=\(debugManagerToken(context.tabManager)),win=\(window?.windowNumber ?? -1),key=\((window?.isKeyWindow ?? false) ? 1 : 0),main=\((window?.isMainWindow ?? false) ? 1 : 0),tabs=\(context.tabManager.tabs.count),selected=\(selected)}"
            }
            .sorted()
            .joined(separator: ",")

        let eventWindowNumber = event.map { String($0.windowNumber) } ?? "nil"
        let eventWindow = event?.window
        return "eventWinNum=\(eventWindowNumber) eventWin={\(debugWindowToken(eventWindow))} keyWin={\(debugWindowToken(shortcutRoutingKeyWindow))} mainWin={\(debugWindowToken(NSApp.mainWindow))} activeMgr=\(debugManagerToken(activeManager)) activeWinId=\(activeWindowId) activeSelected=\(selectedWorkspace) contexts=[\(contexts)]"
    }
#endif

    private func mainWindowForShortcutEvent(_ event: NSEvent) -> NSWindow? {
        if let context = mainWindowContext(forShortcutEvent: event, debugSource: "shortcut.window"),
           let window = resolvedWindow(for: context) {
            return window
        }
        if let window = resolvedShortcutEventWindow(event),
           isMainTerminalWindow(window) {
            return window
        }
        if let keyWindow = shortcutRoutingKeyWindow, isMainTerminalWindow(keyWindow) {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow, isMainTerminalWindow(mainWindow) {
            return mainWindow
        }
        return nil
    }

    private func resolvedShortcutEventWindow(_ event: NSEvent) -> NSWindow? {
        if let window = event.window {
            return window
        }
        let eventWindowNumber = event.windowNumber
        guard eventWindowNumber > 0 else { return nil }
#if DEBUG
        if let window = debugShortcutRoutingFocusedWindowOverrideForTesting.window,
           window.windowNumber == eventWindowNumber {
            return window
        }
#endif
        return NSApp.window(withWindowNumber: eventWindowNumber)
    }

    private func mainWindowForFocusedCloseShortcut(event: NSEvent) -> NSWindow? {
        // Close shortcuts are focused-window commands. Some AppKit key-equivalent
        // paths can preserve stale event window metadata after a new window becomes
        // key, so prefer the actual focused window before falling back to event data.
        if let keyWindow = shortcutRoutingKeyWindow, isMainTerminalWindow(keyWindow) {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow, isMainTerminalWindow(mainWindow) {
            return mainWindow
        }
        return mainWindowForShortcutEvent(event)
    }

    private func tabManagerForFocusedCloseShortcut(event: NSEvent) -> TabManager? {
        if let targetWindow = mainWindowForFocusedCloseShortcut(event: event) {
            return synchronizeActiveMainWindowContext(preferredWindow: targetWindow)
        }
        return preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
    }

    private func auxiliaryWindowForFocusedCloseShortcut(event: NSEvent) -> NSWindow? {
        [
            shortcutRoutingKeyWindow,
            NSApp.mainWindow,
            resolvedShortcutEventWindow(event),
        ]
        .compactMap { $0 }
        .first { cmuxWindowShouldOwnCloseShortcut($0) }
    }

    /// Re-sync app-level active window pointers from the currently focused main terminal window.
    /// This keeps menu/shortcut actions window-scoped even if the cached `tabManager` drifts.
    @discardableResult
    func synchronizeActiveMainWindowContext(preferredWindow: NSWindow? = nil) -> TabManager? {
        let (context, source): (MainWindowContext?, String) = {
            if let preferredWindow,
               let context = contextForMainWindow(preferredWindow) {
                return (context, "preferredWindow")
            }
            if let context = contextForMainWindow(shortcutRoutingKeyWindow) {
                return (context, "keyWindow")
            }
            if let context = contextForMainWindow(NSApp.mainWindow) {
                return (context, "mainWindow")
            }
            if let activeManager = tabManager,
               let activeContext = mainWindowContexts.values.first(where: { $0.tabManager === activeManager }) {
                return (activeContext, "activeManager")
            }
            return (mainWindowContexts.values.first, "firstContextFallback")
        }()

#if DEBUG
        let beforeManagerToken = debugManagerToken(tabManager)
        cmuxDebugLog(
            "shortcut.sync.pre source=\(source) preferred={\(debugWindowToken(preferredWindow))} chosen={\(debugContextToken(context))} \(debugShortcutRouteSnapshot())"
        )
#endif
        guard let context else { return tabManager }
        let alreadyActive =
            tabManager === context.tabManager
            && sidebarState === context.sidebarState
            && sidebarSelectionState === context.sidebarSelectionState
        if alreadyActive {
#if DEBUG
            cmuxDebugLog(
                "shortcut.sync.post source=\(source) beforeMgr=\(beforeManagerToken) afterMgr=\(debugManagerToken(tabManager)) chosen={\(debugContextToken(context))} nochange=1 \(debugShortcutRouteSnapshot())"
            )
#endif
            return context.tabManager
        }
        if let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
        } else {
            tabManager = context.tabManager
            sidebarState = context.sidebarState
            sidebarSelectionState = context.sidebarSelectionState
            fileExplorerState = context.fileExplorerState
            TerminalController.shared.setActiveTabManager(context.tabManager)
        }
#if DEBUG
        cmuxDebugLog(
            "shortcut.sync.post source=\(source) beforeMgr=\(beforeManagerToken) afterMgr=\(debugManagerToken(tabManager)) chosen={\(debugContextToken(context))} \(debugShortcutRouteSnapshot())"
        )
#endif
        return context.tabManager
    }

    struct FocusedTerminalShortcutContext {
        let tabManager: TabManager
        let workspaceId: UUID
        let panelId: UUID
    }

    private func resolveShortcutTabManager(for tabId: UUID, preferredWindow: NSWindow? = nil) -> TabManager? {
        if let manager = tabManagerFor(tabId: tabId) {
            return manager
        }
        if let preferredWindow,
           let context = contextForMainWindow(preferredWindow),
           context.tabManager.tabs.contains(where: { $0.id == tabId }) {
            return context.tabManager
        }
        if let activeManager = tabManager,
           activeManager.tabs.contains(where: { $0.id == tabId }) {
            return activeManager
        }
        return nil
    }

    /// The focused workspace/surface for the focused-mark flow, resolved exactly
    /// as the legacy `focusedNotificationTarget(preferredWindow:)` did: the
    /// first-responder terminal, else the preferred/key/main window's selected
    /// tab, else the active tab manager. Returns `(tabId, surfaceId)` so the
    /// `FocusedNotificationResolving` seam adapter (a separate file) can build the
    /// package's value-typed target without reaching the private
    /// `FocusedTerminalShortcutContext`.
    func resolveFocusedNotificationTarget(preferredWindow: NSWindow?) -> (tabId: UUID, surfaceId: UUID?)? {
        if let terminalContext = focusedTerminalShortcutContext(preferredWindow: preferredWindow) {
            return (terminalContext.workspaceId, terminalContext.panelId)
        }

        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
        if let context = contextForMainWindow(targetWindow),
           let selectedTabId = context.tabManager.selectedTabId ?? context.tabManager.tabs.first?.id {
            return (selectedTabId, context.tabManager.focusedSurfaceId(for: selectedTabId))
        }

        if let activeManager = tabManager,
           let selectedTabId = activeManager.selectedTabId ?? activeManager.tabs.first?.id {
            return (selectedTabId, activeManager.focusedSurfaceId(for: selectedTabId))
        }

        return nil
    }

    func focusedTerminalShortcutContext(preferredWindow: NSWindow? = nil) -> FocusedTerminalShortcutContext? {
        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
        let responder = shortcutRoutingFirstResponder(preferredWindow: targetWindow)
        guard let ghosttyView = responder.cmuxStrictOwningGhosttyView(),
              let workspaceId = ghosttyView.tabId,
              let panelId = ghosttyView.terminalSurface?.id,
              let manager = resolveShortcutTabManager(for: workspaceId, preferredWindow: targetWindow) else {
            return nil
        }
        return FocusedTerminalShortcutContext(
            tabManager: manager,
            workspaceId: workspaceId,
            panelId: panelId
        )
    }

    private func preferredMainWindowContextForShortcuts(event: NSEvent) -> MainWindowContext? {
        if let context = contextForMainWindow(event.window) {
            return context
        }
        if let context = contextForMainWindow(shortcutRoutingKeyWindow) {
            return context
        }
        if let context = contextForMainWindow(NSApp.mainWindow) {
            return context
        }
        if let activeManager = tabManager,
           let activeContext = mainWindowContexts.values.first(where: { $0.tabManager === activeManager }) {
            return activeContext
        }
        return mainWindowContexts.values.first
    }

    /// Establishes the AppKit and cmux focus owners for an action originating
    /// inside a particular main window. Custom titlebar controls consume their
    /// mouse-down before AppKit's normal dispatch, so they explicitly assume
    /// responsibility for the key-window transfer that dispatch would have
    /// performed.
    @discardableResult
    func prepareSenderRelativeMainWindowAction(in window: NSWindow) -> MainWindowContext? {
        guard let context = senderRelativeMainWindowContext(for: window) else {
            return nil
        }
        mainWindowVisibilityController.focusForInWindowCommand(
            window,
            reason: .senderRelativeAction
        )
        return context
    }

    func preferredRegisteredMainWindowContext(preferredWindow: NSWindow? = nil) -> MainWindowContext? {
        if let preferredWindow,
           let context = contextForMainWindow(preferredWindow) {
            return context
        }
        if let context = contextForMainWindow(shortcutRoutingKeyWindow) {
            return context
        }
        if let context = contextForMainWindow(NSApp.mainWindow) {
            return context
        }
        if let activeManager = tabManager,
           let activeContext = mainWindowContexts.values.first(where: { $0.tabManager === activeManager }) {
            return activeContext
        }
        return mainWindowContexts.values.first
    }

    private func activateMainWindowContextForShortcutEvent(_ event: NSEvent) {
        let preferredWindow = mainWindowForShortcutEvent(event)
#if DEBUG
        cmuxDebugLog(
            "shortcut.activate.pre event=\(NSWindow.keyDescription(event)) preferred={\(debugWindowToken(preferredWindow))} \(debugShortcutRouteSnapshot(event: event))"
        )
#endif
        _ = synchronizeActiveMainWindowContext(preferredWindow: preferredWindow)
#if DEBUG
        cmuxDebugLog(
            "shortcut.activate.post event=\(NSWindow.keyDescription(event)) preferred={\(debugWindowToken(preferredWindow))} \(debugShortcutRouteSnapshot(event: event))"
        )
#endif
    }

    @discardableResult
    func toggleSidebarInActiveMainWindow(preferredWindow: NSWindow? = nil) -> Bool {
        if let preferredWindow {
            guard let preferredContext = prepareSenderRelativeMainWindowAction(
                in: preferredWindow
            ) else {
                return false
            }
            preferredContext.sidebarState.toggle()
            return true
        }
        guard let target = sidebarToggleTarget() else {
            return false
        }
        setActiveMainWindow(target.window)
        target.context.sidebarState.toggle()
        return true
    }

    /// The window whose left sidebar ⌘B toggles: the key window, then the main
    /// window, then the active manager's, then any window. Contexts whose
    /// window is gone are discarded along the way. `cmux left-sidebar` uses it
    /// too, so a command without a target acts on the same window as ⌘B
    /// without making that window key.
    func sidebarToggleTarget() -> (context: MainWindowContext, window: NSWindow)? {
        func windowedTarget(_ context: MainWindowContext) -> (context: MainWindowContext, window: NSWindow)? {
            guard let window = resolvedWindow(for: context) else {
                discardOrphanedMainWindowContext(context)
                return nil
            }
            return (context, window)
        }

        if let keyWindow = shortcutRoutingKeyWindow,
           let keyContext = contextForMainTerminalWindow(keyWindow),
           let target = windowedTarget(keyContext) {
            return target
        }
        if let mainWindow = NSApp.mainWindow,
           let mainContext = contextForMainTerminalWindow(mainWindow),
           let target = windowedTarget(mainContext) {
            return target
        }
        if let activeManager = tabManager,
           let activeContext = mainWindowContexts.values.first(where: { $0.tabManager === activeManager }),
           let target = windowedTarget(activeContext) {
            return target
        }
        for fallbackContext in Array(mainWindowContexts.values) {
            if let target = windowedTarget(fallbackContext) {
                return target
            }
        }
        return nil
    }

    @discardableResult
    func toggleRightSidebarInActiveMainWindow(preferredWindow: NSWindow? = nil) -> Bool {
        guard let context = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow) else {
            if let fileExplorerState {
                fileExplorerState.toggle()
                return true
            }
            return false
        }

        let window = context.window ?? windowForMainWindowId(context.windowId)
        if let window {
            setActiveMainWindow(window)
        }

        guard let state = context.fileExplorerState ?? fileExplorerState else {
            return false
        }
        let wasVisible = state.isVisible
        state.toggle()
        if wasVisible && !state.isVisible {
            _ = context.keyboardFocusCoordinator.restoreTerminalFocusAfterRightSidebarHiddenIfNeeded()
        }
        return true
    }

    func applyRightSidebarRemoteCommand(
        _ command: RightSidebarRemoteCommand,
        target: SidebarRemoteTarget = SidebarRemoteTarget()
    ) -> RightSidebarRemoteApplyResult {
        let context = sidebarRemoteContext(target: target)
        if !target.isActiveTarget, context == nil {
            return .failure(String(localized: "rightSidebar.remote.error.targetNotFound", defaultValue: "ERROR: Right sidebar target not found"))
        }
        let state: FileExplorerState?
        if target.isActiveTarget {
            state = context?.fileExplorerState ?? fileExplorerState
        } else {
            state = context?.fileExplorerState
        }
        guard let state else {
            return .failure(String(localized: "rightSidebar.remote.error.stateUnavailable", defaultValue: "ERROR: Right sidebar state not available"))
        }

        let preferredWindow = context.flatMap { $0.window ?? windowForMainWindowId($0.windowId) }
        let requiresWindowFocus: Bool
        switch command {
        case .focus:
            requiresWindowFocus = true
        case .setMode(_, let focus), .setCustomSidebar(_, let focus):
            requiresWindowFocus = focus
        case .toggle, .show, .hide, .getState:
            requiresWindowFocus = false
        }
        if requiresWindowFocus, !target.isActiveTarget, preferredWindow == nil {
            return .failure(String(localized: "rightSidebar.remote.error.targetNotFound", defaultValue: "ERROR: Right sidebar target not found"))
        }

        switch command {
        case .toggle:
            guard target.isActiveTarget || preferredWindow != nil else {
                return .failure(String(localized: "rightSidebar.remote.error.targetNotFound", defaultValue: "ERROR: Right sidebar target not found"))
            }
            guard toggleRightSidebarInActiveMainWindow(preferredWindow: preferredWindow) else {
                return .failure(String(localized: "rightSidebar.remote.error.unavailable", defaultValue: "ERROR: Right sidebar not available"))
            }
            return .ok

        case .show:
            guard !state.isVisible else {
                return .ok
            }
            guard target.isActiveTarget || preferredWindow != nil else {
                return .failure(String(localized: "rightSidebar.remote.error.targetNotFound", defaultValue: "ERROR: Right sidebar target not found"))
            }
            guard toggleRightSidebarInActiveMainWindow(preferredWindow: preferredWindow) else {
                return .failure(String(localized: "rightSidebar.remote.error.unavailable", defaultValue: "ERROR: Right sidebar not available"))
            }
            return .ok

        case .hide:
            let wasVisible = state.isVisible
            state.setVisible(false)
            if wasVisible {
                _ = context?.keyboardFocusCoordinator.restoreTerminalFocusAfterRightSidebarHiddenIfNeeded()
            }
            return .ok

        case .focus:
            // Remote focus should preserve the currently selected sidebar mode
            // instead of reviving a stale keyboard-focus memory.
            guard focusRightSidebarInActiveMainWindow(mode: state.mode, preferredWindow: preferredWindow) else {
                return .failure(String(localized: "rightSidebar.remote.error.focusFailed", defaultValue: "ERROR: Failed to focus right sidebar"))
            }
            return .ok

        case .setMode(let mode, let focus):
            guard mode.isAvailable() else {
                return .failure(String(localized: "rightSidebar.remote.error.modeUnavailable", defaultValue: "ERROR: Right sidebar mode '\(mode.rawValue)' is not available"))
            }
            if focus {
                guard focusRightSidebarInActiveMainWindow(mode: mode, focusFirstItem: true, preferredWindow: preferredWindow) else {
                    return .failure(String(localized: "rightSidebar.remote.error.focusFailed", defaultValue: "ERROR: Failed to focus right sidebar"))
                }
            } else {
                state.setVisible(true)
                state.mode = mode
                context?.keyboardFocusCoordinator.rememberRightSidebarMode(mode)
            }
            return .ok

        case .setCustomSidebar(let name, let focus):
            guard CmuxExtensionSidebarSelection.customSidebarsEnabled else {
                return .failure(String(localized: "rightSidebar.remote.error.customSidebarsDisabled", defaultValue: "ERROR: Custom sidebars are disabled (enable them in Settings → Beta Features)"))
            }
            if let name {
                guard CmuxExtensionSidebarSelection.customSidebarFileURL(forName: name) != nil else {
                    return .failure(String(localized: "rightSidebar.remote.error.customSidebarNotFound", defaultValue: "ERROR: No custom sidebar named '\(name)' in ~/.config/cmux/sidebars"))
                }
                state.selectCustomSidebar(name: name)
            }
            guard let selected = state.customSidebarName,
                  CmuxExtensionSidebarSelection.customSidebarFileURL(forName: selected) != nil else {
                return .failure(String(localized: "rightSidebar.remote.error.customSidebarUnset", defaultValue: "ERROR: No custom sidebar selected; run right_sidebar set custom <name>"))
            }
            if focus {
                guard focusRightSidebarInActiveMainWindow(mode: .customSidebar, focusFirstItem: true, preferredWindow: preferredWindow) else {
                    return .failure(String(localized: "rightSidebar.remote.error.focusFailed", defaultValue: "ERROR: Failed to focus right sidebar"))
                }
            } else {
                state.setVisible(true)
                state.mode = .customSidebar
                context?.keyboardFocusCoordinator.rememberRightSidebarMode(.customSidebar)
            }
            return .ok
        case .getState:
            return .state(.init(visible: state.isVisible, modeRawValue: state.rightSidebarRemoteModeRawValue))
        }
    }

    @discardableResult
    func selectCustomSidebarInRightPanel(name: String) -> Bool {
        if case .ok = applyRightSidebarRemoteCommand(.setCustomSidebar(name: name, focus: true)) {
            return true
        }
        return false
    }

    /// Opens My Devices in the selected main window and scopes its reveal request
    /// to that window so another mounted Machines panel cannot consume it first.
    @MainActor
    func openDevicesSidebarAndReveal(
        instance: SurfaceDeviceInstanceID,
        registry: DeviceSurfaceProviderRegistry
    ) -> RightSidebarRemoteApplyResult? {
        guard let context = preferredRegisteredMainWindowContext() else { return nil }
        let target = SidebarRemoteTarget(windowId: context.windowId)
        let result = applyRightSidebarRemoteCommand(.setMode(.machines, focus: true), target: target)
        switch result {
        case .ok, .state:
            registry.reveal(instance: instance, windowID: context.windowId)
        case .failure:
            break
        }
        return result
    }

    func sidebarRemoteContext(target: SidebarRemoteTarget) -> MainWindowContext? {
        if let windowId = target.windowId {
            return mainWindowContexts.values.first(where: { $0.windowId == windowId })
        }
        if let workspaceId = target.workspaceId {
            return mainWindowContexts.values.first { context in
                context.tabManager.tabs.contains(where: { $0.id == workspaceId })
            }
        }
        return preferredRegisteredMainWindowContext()
    }

    @discardableResult
    func closeRightSidebarInActiveMainWindow(preferredWindow: NSWindow? = nil) -> Bool {
        guard let context = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow) else {
            guard let fileExplorerState else {
                return false
            }
            fileExplorerState.setVisible(false)
            return true
        }

        let window = context.window ?? windowForMainWindowId(context.windowId)
        if let window {
            setActiveMainWindow(window)
        }

        guard let state = context.fileExplorerState ?? fileExplorerState else {
            return false
        }
        let wasVisible = state.isVisible
        state.setVisible(false)
        if wasVisible && !state.isVisible {
            _ = context.keyboardFocusCoordinator.restoreTerminalFocusAfterRightSidebarHiddenIfNeeded()
        }
        return true
    }

    @discardableResult
    func restoreTerminalFocusAfterRightSidebarHidden(in window: NSWindow?) -> Bool {
        let context = preferredRegisteredMainWindowContext(preferredWindow: window)
        return context?.keyboardFocusCoordinator.restoreTerminalFocusAfterRightSidebarHiddenIfNeeded() ?? false
    }

    @discardableResult
    func restoreFocusedMainPanelFocusFromRightSidebar(preferredWindow: NSWindow? = nil) -> Bool {
        guard let context = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow) else {
            return false
        }
        let window = context.window ?? windowForMainWindowId(context.windowId) ?? preferredWindow
        if let window {
            setActiveMainWindow(window)
        }
        return context.keyboardFocusCoordinator.restoreFocusedPanelFocusFromRightSidebarIfNeeded(
            currentResponder: window?.firstResponder
        )
    }

    @discardableResult
    private func restoreFocusedMainPanelFocusForShortcut(event: NSEvent) -> Bool {
        let preferredWindow = mainWindowForShortcutEvent(event) ?? event.window ?? shortcutRoutingActiveWindow
        return restoreFocusedMainPanelFocusFromRightSidebar(preferredWindow: preferredWindow)
    }

    func keyboardFocusCoordinator(for window: NSWindow?) -> MainWindowFocusController? {
        guard let window else { return nil }
        return contextForMainWindow(window)?.keyboardFocusCoordinator
            ?? contextForMainTerminalWindow(window)?.keyboardFocusCoordinator
    }

    func isRightSidebarFocusResponder(_ responder: NSResponder, in window: NSWindow?) -> Bool {
        // A responder reparented out of `window` (stranded) is not this window's right-sidebar focus
        // owner even when its type matches `ownsRightSidebarFocus`. Requiring window membership keeps a
        // stranded host from being treated as a legitimate focus owner that blocks focus recovery
        // (issue #5269).
        guard let window, (responder as? NSView)?.window === window else { return false }
        return keyboardFocusCoordinator(for: window)?.ownsRightSidebarFocus(responder) == true
    }

    func shouldRouteRightSidebarModeShortcut(in window: NSWindow?) -> Bool {
        guard let window else { return false }
        let sidebarIntentActive = keyboardFocusCoordinator(for: window)?.activeRightSidebarMode != nil
        guard let responder = window.firstResponder else { return sidebarIntentActive }
        if isRightSidebarFocusResponder(responder, in: window) { return true }
        if sidebarIntentActive, responder is NSWindow { return true }
        if terminalKeyboardFocusRequest(for: responder) != nil { return false }
        guard let ghosttyView = responder.cmuxStrictOwningGhosttyView(),
              let panelId = ghosttyView.terminalSurface?.id else { return false }
        return GhosttyApp.terminalSurfaceRegistry.isRightSidebarDockSurface(id: panelId)
    }

    func allowsTerminalKeyboardFocus(
        workspaceId: UUID,
        panelId: UUID,
        in window: NSWindow?
    ) -> Bool {
        keyboardFocusCoordinator(for: window)?.allowsTerminalFocus(workspaceId: workspaceId, panelId: panelId) ?? true
    }

    func ownsMainPanelKeyboardFocus(
        workspaceId: UUID,
        containerPanelId: UUID,
        surfaceId: UUID,
        in window: NSWindow?
    ) -> Bool {
        keyboardFocusCoordinator(for: window)?.ownsMainPanelInputFocus(
            workspaceId: workspaceId,
            containerPanelId: containerPanelId,
            surfaceId: surfaceId
        ) ?? false
    }

    func syncBonsplitTabShortcutHintEligibility(in window: NSWindow?) {
        if let coordinator = keyboardFocusCoordinator(for: window) {
            coordinator.syncBonsplitTabShortcutHintEligibility()
            return
        }
        for context in mainWindowContexts.values {
            context.keyboardFocusCoordinator.syncBonsplitTabShortcutHintEligibility()
        }
    }

    fileprivate struct TerminalKeyboardFocusRequest {
        let workspaceId: UUID
        let panelId: UUID
        let ghosttyView: GhosttyNSView
    }

    fileprivate func terminalKeyboardFocusRequest(for responder: NSResponder?) -> TerminalKeyboardFocusRequest? {
        guard let ghosttyView = responder.cmuxTerminalFocusOwningGhosttyView(),
              let workspaceId = ghosttyView.tabId,
              let panelId = ghosttyView.terminalSurface?.id else {
            return nil
        }
        if GhosttyApp.terminalSurfaceRegistry.isRightSidebarDockSurface(id: panelId) {
            return nil
        }
        return TerminalKeyboardFocusRequest(
            workspaceId: workspaceId,
            panelId: panelId,
            ghosttyView: ghosttyView
        )
    }

    func allowsTerminalKeyboardFocus(for responder: NSResponder?, in window: NSWindow?) -> Bool {
        guard let request = terminalKeyboardFocusRequest(for: responder) else {
            return true
        }
        return allowsTerminalKeyboardFocus(
            workspaceId: request.workspaceId,
            panelId: request.panelId,
            in: window
        )
    }

    func noteTerminalKeyboardFocusIntent(workspaceId: UUID, panelId: UUID, in window: NSWindow?) {
        keyboardFocusCoordinator(for: window)?.noteTerminalInteraction(workspaceId: workspaceId, panelId: panelId)
    }

    func noteMainPanelKeyboardFocusIntent(workspaceId: UUID, panelId: UUID, in window: NSWindow?) {
        keyboardFocusCoordinator(for: window)?.noteMainPanelInteraction(workspaceId: workspaceId, panelId: panelId)
    }

    func noteRightSidebarKeyboardFocusIntent(mode: RightSidebarMode, in window: NSWindow?) {
        keyboardFocusCoordinator(for: window)?.noteRightSidebarInteraction(mode: mode)
    }

    func syncKeyboardFocusAfterFirstResponderChange(in window: NSWindow?) {
        keyboardFocusCoordinator(for: window)?.syncAfterResponderChange()
    }

    /// Hands keyboard focus from the right sidebar to the workspace's focused
    /// panel, when the sidebar currently owns it. Used after a sidebar-origin
    /// action opens a panel in the main area (for example a file drag-drop):
    /// the drag never resigns the sidebar's first responder, so without this
    /// the find/shortcut router keeps targeting the sidebar. No-op when the
    /// sidebar does not own focus.
    @discardableResult
    func restoreMainPanelKeyboardFocusFromRightSidebar(in window: NSWindow?) -> Bool {
        keyboardFocusCoordinator(for: window)?
            .restoreFocusedPanelFocusFromRightSidebarIfNeeded() ?? false
    }

    @discardableResult
    func focusRightSidebarInActiveMainWindow(
        mode requestedMode: RightSidebarMode? = nil,
        focusFirstItem: Bool = true,
        preferredWindow: NSWindow? = nil
    ) -> Bool {
        let context = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow)

        guard let context else {
#if DEBUG
            dlog(
                "rs.focus.app.abort reason=noContext preferred={\(debugWindowToken(preferredWindow))} " +
                "\(debugShortcutRouteSnapshot())"
            )
#endif
            return false
        }
        guard context.keyboardFocusCoordinator.canFocusRightSidebar(mode: requestedMode) else {
#if DEBUG
            dlog(
                "rs.focus.app.abort reason=unavailable requested=\(requestedMode?.rawValue ?? "nil") " +
                    "preferred={\(debugWindowToken(preferredWindow))} context={\(debugContextToken(context))}"
            )
#endif
            return false
        }
        let window = context.window ?? windowForMainWindowId(context.windowId)
#if DEBUG
        let beforeResponder = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let beforeState = context.fileExplorerState ?? fileExplorerState
        dlog(
            "rs.focus.app.begin preferred={\(debugWindowToken(preferredWindow))} " +
            "context={\(debugContextToken(context))} targetWin={\(debugWindowToken(window))} " +
            "visible=\((beforeState?.isVisible ?? false) ? 1 : 0) mode=\(beforeState?.mode.rawValue ?? "nil") " +
            "fr=\(beforeResponder)"
        )
#endif
        if let window {
            mainWindowVisibilityController.focusForInWindowCommand(window, reason: .rightSidebarFocus)
        }
        let result = context.keyboardFocusCoordinator.focusRightSidebar(
            mode: requestedMode,
            focusFirstItem: focusFirstItem
        )
#if DEBUG
        let afterResponder = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "rs.focus.app.end requested=1 result=\(result ? 1 : 0) " +
            "mode=\(requestedMode?.rawValue ?? (context.fileExplorerState?.mode.rawValue ?? "nil")) " +
            "targetWin={\(debugWindowToken(window))} fr=\(afterResponder)"
        )
#endif
        return result
    }

#if DEBUG
    func debugRevealRightSidebarInActiveMainWindow(
        mode: RightSidebarMode,
        focusFirstItem: Bool,
        preferredWindow: NSWindow? = nil
    ) -> (
        revealed: Bool,
        focusApplied: Bool,
        contextFound: Bool,
        stateFound: Bool,
        visible: Bool,
        activeMode: String?
    ) {
        let context = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow)
        let window = context.flatMap { $0.window ?? windowForMainWindowId($0.windowId) }
        if let window {
            if !window.isKeyWindow {
                if !NSApp.isActive {
                    NSRunningApplication.current.activate(options: [.activateAllWindows])
                }
                window.makeKeyAndOrderFront(nil)
            }
            setActiveMainWindow(window)
        }

        guard let state = context?.fileExplorerState ?? fileExplorerState else {
            return (
                revealed: false,
                focusApplied: false,
                contextFound: context != nil,
                stateFound: false,
                visible: false,
                activeMode: nil
            )
        }

        if state.mode != mode {
            state.mode = mode
        }
        state.setVisible(true)

        let focusApplied = context?.keyboardFocusCoordinator.focusRightSidebar(
            mode: mode,
            focusFirstItem: focusFirstItem
        ) ?? false

        return (
            revealed: state.isVisible && state.mode == mode,
            focusApplied: focusApplied,
            contextFound: context != nil,
            stateFound: true,
            visible: state.isVisible,
            activeMode: state.mode.rawValue
        )
    }
#endif

    /// Applies the command-palette Cloud policy to shared entry points such as
    /// keyboard shortcuts, menus, and direct Cloud VM handlers. Keeping this
    /// check here prevents a local-resource shortcut from bypassing the same
    /// capability decision used while materializing the palette.
    func commandPaletteCloudCapabilityAllows(
        commandId: String,
        tabManager preferredTabManager: TabManager? = nil,
        preferredWindow: NSWindow? = nil
    ) -> Bool {
        let context = preferredTabManager.flatMap { mainWindowContext(for: $0) }
            ?? preferredWindow.flatMap { contextForMainWindow($0) }
            ?? preferredMainWindowContextForWorkspaceCreation(
                event: nil,
                debugSource: "commandPalette.cloudCapability"
            )
        guard let workspace = context?.tabManager.selectedWorkspace else {
            return true
        }

        var snapshot = CommandPaletteContextSnapshot()
        snapshot.setBool(
            CommandPaletteContextKeys.workspaceIsCloud,
            workspace.isManagedCloudVMWorkspace || workspace.cloudVMID != nil
        )
        let cloudCapabilities = workspace.cloudVMID.flatMap { vmID in
            (SurfaceCatalog.shared.provider(for: .cloud(vmID)) as? CmuxTuiSurfaceProvider)?.capabilities
        }
        snapshot.setBool(CommandPaletteContextKeys.cloudVMCapabilitiesKnown, cloudCapabilities != nil)
        snapshot.setBool(CommandPaletteContextKeys.cloudVMSupportsFork, cloudCapabilities?.canFork ?? true)
        snapshot.setBool(CommandPaletteContextKeys.cloudVMSupportsSnapshot, cloudCapabilities?.snapshot ?? true)
        snapshot.setBool(CommandPaletteContextKeys.cloudVMSupportsRestore, cloudCapabilities?.restore ?? true)
        snapshot.setBool(CommandPaletteContextKeys.cloudVMSupportsPorts, cloudCapabilities?.ports ?? true)
        snapshot.setBool(CommandPaletteContextKeys.cloudVMSupportsExec, cloudCapabilities?.exec ?? true)
        return CommandPaletteCloudCapabilityPolicy().allows(
            commandId: commandId,
            context: snapshot
        )
    }

    @discardableResult
    func focusFileSearchInActiveMainWindow(preferredWindow: NSWindow? = nil) -> Bool {
        guard commandPaletteCloudCapabilityAllows(
            commandId: "palette.findInDirectory",
            preferredWindow: preferredWindow
        ) else {
            NSSound.beep()
            return false
        }
        let context = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow)

        guard let context else {
#if DEBUG
            dlog(
                "file.search.focus.app.abort reason=noContext preferred={\(debugWindowToken(preferredWindow))} " +
                "\(debugShortcutRouteSnapshot())"
            )
#endif
            return false
        }
        let window = context.window ?? windowForMainWindowId(context.windowId)
#if DEBUG
        let beforeResponder = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "file.search.focus.app.begin preferred={\(debugWindowToken(preferredWindow))} " +
            "context={\(debugContextToken(context))} targetWin={\(debugWindowToken(window))} " +
            "fr=\(beforeResponder)"
        )
#endif
        if let window {
            mainWindowVisibilityController.focusForInWindowCommand(window, reason: .fileSearchFocus)
        }
        let result = context.keyboardFocusCoordinator.focusFileSearch()
#if DEBUG
        let afterResponder = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "file.search.focus.app.end result=\(result ? 1 : 0) " +
            "targetWin={\(debugWindowToken(window))} fr=\(afterResponder)"
        )
#endif
        return result
    }

    @discardableResult
    func performFindShortcutInActiveMainWindow(preferredWindow: NSWindow? = nil) -> Bool {
        let context = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow)

        guard let context else {
#if DEBUG
            dlog(
                "find.shortcut.app.abort reason=noContext preferred={\(debugWindowToken(preferredWindow))} " +
                "\(debugShortcutRouteSnapshot())"
            )
#endif
            return false
        }
        let window = context.window ?? windowForMainWindowId(context.windowId)
#if DEBUG
        let beforeResponder = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "find.shortcut.app.begin preferred={\(debugWindowToken(preferredWindow))} " +
            "context={\(debugContextToken(context))} targetWin={\(debugWindowToken(window))} " +
            "fr=\(beforeResponder)"
        )
#endif
        let target = context.keyboardFocusCoordinator.findShortcutTarget(
            currentResponder: window?.firstResponder
        )
        guard target != .none else {
#if DEBUG
            dlog(
                "find.shortcut.app.end target=\(target) result=0 " +
                "targetWin={\(debugWindowToken(window))} fr=\(beforeResponder)"
            )
#endif
            return false
        }

        if let window {
            mainWindowVisibilityController.focusForInWindowCommand(window, reason: .findShortcut)
        }

        let result: Bool
        switch target {
        case .rightSidebarFileSearch:
            result = context.keyboardFocusCoordinator.focusFileSearch()
        case .mainPanelFind:
            result = context.tabManager.startSearch()
        case .none:
            return false
        }
#if DEBUG
        let afterResponder = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "find.shortcut.app.end target=\(target) result=\(result ? 1 : 0) " +
            "targetWin={\(debugWindowToken(window))} fr=\(afterResponder)"
        )
#endif
        return result
    }

    @discardableResult
    func toggleRightSidebarKeyboardFocusInActiveMainWindow(preferredWindow: NSWindow? = nil) -> Bool {
        let context = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow)

        guard let context else {
#if DEBUG
            dlog(
                "rs.focus.toggle.abort reason=noContext preferred={\(debugWindowToken(preferredWindow))} " +
                "\(debugShortcutRouteSnapshot())"
            )
#endif
            return false
        }
        let window = context.window ?? windowForMainWindowId(context.windowId)
#if DEBUG
        let beforeResponder = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "rs.focus.toggle.begin preferred={\(debugWindowToken(preferredWindow))} " +
            "context={\(debugContextToken(context))} targetWin={\(debugWindowToken(window))} " +
            "fr=\(beforeResponder)"
        )
#endif
        if let window {
            mainWindowVisibilityController.focusForInWindowCommand(window, reason: .rightSidebarToggle)
        }
        let result = context.keyboardFocusCoordinator.toggleRightSidebarOrTerminalFocus()
#if DEBUG
        let afterResponder = window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        dlog(
            "rs.focus.toggle.end result=\(result ? 1 : 0) " +
            "targetWin={\(debugWindowToken(window))} fr=\(afterResponder)"
        )
#endif
        return result
    }

    func sidebarVisibility(windowId: UUID) -> Bool? {
        mainWindowContexts.values.first(where: { $0.windowId == windowId })?.sidebarState.isVisible
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu(title: "")
        let newWindowItem = NSMenuItem(
            title: String(localized: "menu.file.newWindow", defaultValue: "New Window"),
            action: #selector(openNewMainWindow(_:)),
            keyEquivalent: ""
        )
        newWindowItem.target = self
        menu.addItem(newWindowItem)
        return menu
    }

    @objc func openNewMainWindow(_ sender: Any?) {
        _ = createMainWindow(sourceWindow: preferredSourceWindowForNewMainWindow(sender: sender))
    }

    func openNewMainWindow(preferredWindow: NSWindow?) {
        _ = createMainWindow(sourceWindow: preferredWindow)
    }

    private func preferredSourceWindowForNewMainWindow(sender: Any?) -> NSWindow? {
        if let window = sender as? NSWindow, isMainTerminalWindow(window) {
            return window
        }
        if let event = currentKeyboardShortcutEvent(),
           let window = mainWindowForShortcutEvent(event) {
            return window
        }
        if let keyWindow = shortcutRoutingKeyWindow, isMainTerminalWindow(keyWindow) {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow, isMainTerminalWindow(mainWindow) {
            return mainWindow
        }
        if let context = preferredRegisteredMainWindowContext(),
           let window = resolvedWindow(for: context) {
            return window
        }
        return nil
    }

    private func currentKeyboardShortcutEvent() -> NSEvent? {
        guard let event = NSApp.currentEvent,
              event.type == .keyDown || event.type == .keyUp else {
            return nil
        }
        return event
    }

    func scheduleInitialMainWindowBootstrap(debugSource: String) {
        guard !didScheduleInitialMainWindowBootstrap else { return }
        didScheduleInitialMainWindowBootstrap = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.didHandleExplicitOpenIntentAtStartup {
                self.didScheduleInitialMainWindowBootstrap = false
                return
            }
            if self.isWaitingForStartupCrashRecoveryProbe {
                self.didScheduleInitialMainWindowBootstrap = false
                if self.deferredInitialMainWindowBootstrapDebugSource == nil {
                    self.deferredInitialMainWindowBootstrapDebugSource = debugSource
                }
                return
            }
            if self.shouldDeferInitialMainWindowBootstrapForExternalConfirmation { self.didScheduleInitialMainWindowBootstrap = false; return }
            self.bootstrapInitialMainWindowIfNeeded(debugSource: debugSource)
        }
    }

    /// Tracks the `TabManager` instance SwiftUI installs for the app's
    /// bootstrap scene so the first real main-window activation can retire it.
    func adoptInitialMainWindowBootstrapManager(_ bootstrapManager: TabManager) {
        guard !bootstrapManager.isFinalizedForWindowClose else { return }
        guard mainWindowContexts.isEmpty else {
            finalizeRejectedMainWindowRegistrationIfUnowned(bootstrapManager)
            return
        }

        let priorOwner = tabManager
        tabManager = bootstrapManager
        if let priorOwner, priorOwner !== bootstrapManager {
            finalizeRejectedMainWindowRegistrationIfUnowned(priorOwner)
        }
    }

    @discardableResult
    func bootstrapInitialMainWindowIfNeeded(
        debugSource: String,
        shouldActivate: Bool = true,
        suppressWelcome: Bool = false
    ) -> UUID {
        reserveInitialSocketPathIfNeeded()
        // Restored terminals can execute their short `cmux restore` input as
        // soon as their PTY comes up. Bind the transport before constructing
        // those surfaces; main-actor command routing naturally waits until the
        // restore pass has registered their windows and bindings.
        reconcileSocketListenerConfiguration(source: "bootstrapInitialMainWindow.preRestore")
        let windowId = ensureInitialMainWindowIfNeeded(
            shouldActivate: shouldActivate,
            suppressWelcome: suppressWelcome
        )
        if let manager = tabManagerFor(windowId: windowId)
            ?? mainWindowContexts.values.first(where: { $0.windowId == windowId })?.tabManager
            ?? preferredRegisteredMainWindowContext()?.tabManager
            ?? mainWindowContexts.values.first?.tabManager {
            startSocketListenerIfEnabled(
                tabManager: manager,
                source: "bootstrapInitialMainWindow.\(debugSource)"
            )
            MobileHostService.shared.start()
        }
        guard !didBootstrapInitialMainWindow else { return windowId }

        didBootstrapInitialMainWindow = true
        if ProcessInfo.processInfo.environment["CMUX_UI_TEST_SHOW_SETTINGS"] == "1" {
            openPreferencesWindow(debugSource: "uiTestShowSettings.\(debugSource)")
        }
        return windowId
    }

    @discardableResult
    func ensureInitialMainWindowIfNeeded(
        shouldActivate: Bool = true,
        suppressWelcome: Bool = false
    ) -> UUID {
        for context in sortedMainWindowContextsForSessionSnapshot() {
            guard let window = resolvedWindow(for: context) else { continue }
            if shouldActivate {
                mainWindowVisibilityController.focus(
                    window,
                    reason: .ensureInitialWindow,
                    activation: .none,
                    respectActivationSuppression: false
                )
            }
            return context.windowId
        }

        return createMainWindow(
            initialTerminalInput: suppressWelcome ? "" : nil,
            preferredWindowId: startupPrimaryWindowIdForInitialMainWindow(),
            shouldActivate: shouldActivate
        )
    }

    private func hasVisibleMainTerminalWindow() -> Bool {
        mainWindowContexts.values.contains { context in
            guard let window = resolvedWindow(for: context) else { return false }
            return window.isVisible && !window.isMiniaturized && window.alphaValue > 0.001
        }
    }

    @discardableResult
    func performNewWorkspaceAction(
        tabManager preferredTabManager: TabManager? = nil,
        event: NSEvent? = nil,
        placementOverride: WorkspacePlacement? = nil,
        debugSource: String = "newWorkspace",
        skipConfiguredAction: Bool = false,
        localOnly: Bool = false
    ) -> Bool {
        // This is the context-following path used by the ordinary New Workspace
        // controls. On an active remote-tmux mirror it follows the routing toggle;
        // `performNewLocalWorkspaceAction` is the explicit local escape hatch.
        //
        // `localOnly` is Cmd+N and the controls that share it: they never start
        // a device or Cloud workspace from the selection, but a custom
        // `ui.newWorkspace.action` is still what they create. `skipConfiguredAction`
        // is the built-in action picked by name, which must not run the
        // configured one in its place.
        let staysLocal = skipConfiguredAction || localOnly
        let context = preferredTabManager.flatMap { mainWindowContext(for: $0) }
            ?? preferredMainWindowContextForWorkspaceCreation(event: event, debugSource: debugSource)
        let manager = context?.tabManager ?? preferredTabManager
        if !staysLocal, let manager, let machine = manager.selectedWorkspace?.deviceMachineForNewWorkspace {
            return deviceWorkspaceCreationCoordinator?.start(on: machine, in: manager) ?? false
        }
        if !staysLocal, let manager,
           let vmID = manager.selectedWorkspace?.cloudVMID,
           !vmID.isEmpty {
            // Once this intent targets a VM, an unavailable or pending cloud
            // operation must never fall through and create a local workspace.
            return performNewCloudWorkspaceOnCurrentMachineAction(tabManager: manager, vmID: vmID)
        }
        return performNewWorkspaceCreationAction(
            initialSurface: .terminal,
            preferredTabManager: preferredTabManager,
            event: event,
            placementOverride: placementOverride,
            debugSource: debugSource,
            skipConfiguredAction: staysLocal,
            runsCustomConfiguredAction: localOnly && !skipConfiguredAction,
            forceLocal: localOnly,
            inheritWorkingDirectoryOverride: staysLocal
                ? manager.map { shouldInheritWorkingDirectoryForLocalWorkspace(in: $0) }
                : nil
        )
    }

    /// Creates a local workspace on this Mac, independent of the selected
    /// Cloud or remote workspace context.
    @discardableResult
    func performNewLocalWorkspaceAction(
        tabManager preferredTabManager: TabManager? = nil,
        event: NSEvent? = nil,
        debugSource: String = "newLocalWorkspace"
    ) -> Bool {
        let manager = preferredTabManager
            ?? event.flatMap { mainWindowContext(forShortcutEvent: $0, debugSource: debugSource)?.tabManager }
            ?? preferredMainWindowContextForWorkspaceCreation(
                event: event,
                debugSource: debugSource
            )?.tabManager
        return performNewWorkspaceCreationAction(
            initialSurface: .terminal,
            preferredTabManager: manager,
            event: event,
            debugSource: debugSource,
            skipConfiguredAction: true,
            forceLocal: true,
            inheritWorkingDirectoryOverride: manager.map { shouldInheritWorkingDirectoryForLocalWorkspace(in: $0) }
        )
    }

    private func shouldInheritWorkingDirectoryForLocalWorkspace(in tabManager: TabManager) -> Bool {
        guard let workspace = tabManager.selectedWorkspace else { return true }
        guard isLocalWorkspaceForLocalCreation(workspace) else { return false }

        // Group creation inherits from the live anchor, which can differ from
        // the selected member after a group is reordered or its anchor is
        // promoted. Keep a local Cmd-N local when that anchor is Cloud or
        // remote, even if the selected member itself is local.
        guard let groupID = workspace.groupId,
              let group = tabManager.workspaceGroups.first(where: { $0.id == groupID }),
              let anchorID = group.liveAnchorWorkspaceId,
              let anchor = tabManager.tabs.first(where: { $0.id == anchorID }) else {
            return true
        }
        return isLocalWorkspaceForLocalCreation(anchor)
    }

    private func isLocalWorkspaceForLocalCreation(_ workspace: Workspace) -> Bool {
        workspace.cloudVMBinding == nil
            && workspace.remoteConfiguration == nil
            && workspace.deviceMachineForNewWorkspace == nil
    }

    /// Empty-area double-click in the sidebar. A configured
    /// `ui.newWorkspace.action` applies here exactly as it does for the `+`
    /// button and File > New Workspace; without one, a plain workspace lands
    /// after the last row, which is what clicking below every row asks for.
    @discardableResult
    func performSidebarEmptyAreaNewWorkspaceAction(tabManager: TabManager) -> Bool {
        // A remote-tmux mirror or remote Mac creates its workspace on the
        // remote side, which decides placement, so the end-of-list override
        // does not apply there. Gate on the SELECTED workspace, not
        // `tabs.contains`: a dedicated remote window can be polluted with a
        // dragged-in local workspace (move targets don't exclude dedicated
        // windows), and `contains` would then misroute a local empty-area
        // double-click into spawning an unwanted tmux session.
        if sidebarEmptyAreaUsesRemoteNewWorkspaceRouting(tabManager: tabManager) {
            return performNewWorkspaceAction(
                tabManager: tabManager,
                debugSource: "sidebar.emptyArea.remote"
            )
        }
        if sidebarEmptyAreaHasConfiguredNewWorkspaceAction(tabManager: tabManager) {
            return performNewWorkspaceAction(
                tabManager: tabManager,
                placementOverride: .end,
                debugSource: "sidebar.emptyArea"
            )
        }
        return tabManager.addWorkspaceIfActive(placementOverride: .end) != nil
    }

    /// Whether a sidebar empty-area creation targets a remote-tmux mirror or a
    /// remote Mac, whose new workspaces are placed by the remote side.
    private func sidebarEmptyAreaUsesRemoteNewWorkspaceRouting(tabManager: TabManager) -> Bool {
        remoteTmuxController.wouldNewWorkspaceSpawnRemote(in: tabManager)
            || tabManager.selectedWorkspace?.deviceMachineForNewWorkspace != nil
    }

    /// Whether the window owning `tabManager` has a `ui.newWorkspace.action`.
    private func sidebarEmptyAreaHasConfiguredNewWorkspaceAction(tabManager: TabManager) -> Bool {
        mainWindowContext(for: tabManager)?.cmuxConfigStore?.resolvedNewWorkspaceAction() != nil
    }

    /// Creates a new workspace whose initial surface is a browser pane in its
    /// default new-tab state with the address bar focused. Shares the window
    /// routing, placement, and naming semantics of `performNewWorkspaceAction`.
    @discardableResult
    func performNewBrowserWorkspaceAction(
        tabManager preferredTabManager: TabManager? = nil,
        event: NSEvent? = nil,
        debugSource: String = "newBrowserWorkspace"
    ) -> Bool {
        guard BrowserAvailabilitySettings.isEnabled() else {
#if DEBUG
            cmuxDebugLog("newBrowserWorkspace.blocked_browser_disabled source=\(debugSource)")
#endif
            NSSound.beep()
            return false
        }
        return performNewWorkspaceCreationAction(
            initialSurface: .browser,
            preferredTabManager: preferredTabManager,
            event: event,
            debugSource: debugSource
        )
    }

    @discardableResult
    func performProUpgradeWorkspaceAction(
        title: String,
        url: URL,
        tabManager preferredTabManager: TabManager? = nil,
        event: NSEvent? = nil,
        debugSource: String = "proUpgradeWorkspace"
    ) -> Workspace? {
        guard BrowserAvailabilitySettings.isEnabled() else {
#if DEBUG
            cmuxDebugLog("proUpgradeWorkspace.blocked_browser_disabled source=\(debugSource)")
#endif
            return nil
        }
        var createdWorkspace: Workspace?
        let didCreate = performNewWorkspaceCreationAction(
            initialSurface: .browser,
            preferredTabManager: preferredTabManager,
            event: event,
            debugSource: debugSource,
            title: title,
            initialBrowserURL: url,
            initialBrowserOmnibarVisible: false,
            initialBrowserTransparentBackground: true,
            applyCreationTitleAsCustomTitle: false,
            focusInitialBrowserAddressBarOnCreate: false,
            createdWorkspaceHandler: { workspace in
                createdWorkspace = workspace
            }
        )
        guard didCreate, let createdWorkspace else { return nil }
        focusInitialBrowserWebView(in: createdWorkspace)
        return createdWorkspace
    }

    /// Opens the mobile pairing flow as a dedicated workspace, reusing the
    /// existing pairing workspace in the target window when one is open.
    ///
    /// - Parameters:
    ///   - preferredTabManager: The target window's workspace manager.
    ///   - preferredWindow: The target main window, when known.
    ///   - focusWorkspace: Whether to select and focus the pairing workspace.
    ///   - enforceFeatureFlag: Whether the Mobile Pairing button flag gates the action.
    ///   - bringWindowForward: Whether to activate the resolved main window.
    ///   - debugSource: The entrypoint name used in debug diagnostics.
    /// - Returns: The reused or newly created pairing workspace, or `nil` when unavailable.
    @discardableResult
    func performMobileConnectWorkspaceAction(
        tabManager preferredTabManager: TabManager? = nil,
        preferredWindow: NSWindow? = nil,
        focusWorkspace: Bool = true,
        enforceFeatureFlag: Bool = true,
        bringWindowForward: Bool = false,
        debugSource: String = "mobileConnect"
    ) -> Workspace? {
        // Shared chokepoint for every pairing-window entry (Settings, palette,
        // menu): pairing is unavailable under a managed remote-control disable.
        guard MobileRemoteControlPolicy.isEnabled else {
#if DEBUG
            cmuxDebugLog("mobileConnect.blocked_managed_policy source=\(debugSource)")
#endif
            return nil
        }
        guard !enforceFeatureFlag || CmuxFeatureFlags.shared.isMobileConnectButtonEnabled else {
#if DEBUG
            cmuxDebugLog("mobileConnect.blocked_flag source=\(debugSource)")
#endif
            return nil
        }
        guard let manager = preferredTabManager
            ?? synchronizeActiveMainWindowContext(preferredWindow: preferredWindow) else {
            return nil
        }
        if bringWindowForward {
            guard let context = mainWindowContext(for: manager),
                  let window = resolvedWindow(for: context),
                  focusWindowForAppActivation(window, reason: .workspaceCreation) else {
                return nil
            }
        }

        if let workspace = manager.tabs.first(where: { workspace in
            workspace.panels.values.contains { $0 is MobilePairingPanel }
        }), let panel = workspace.panels.values.first(where: { $0 is MobilePairingPanel }) {
            if focusWorkspace {
                manager.selectedTabId = workspace.id
                workspace.focusPanel(panel.id)
            }
            return workspace
        }

        let title = String(localized: "mobile.pairing.window.title", defaultValue: "Mobile Pairing")
        guard let workspace = manager.addWorkspaceIfActive(
            title: title,
            select: focusWorkspace,
            eagerLoadTerminal: false,
            autoWelcomeIfNeeded: false,
            autoRefreshMetadata: false,
            allowTextBoxFocusDefault: false
        ) else {
            return nil
        }
        guard let initialPanelID = workspace.focusedPanelId,
              let paneID = workspace.paneId(forPanelId: initialPanelID),
              workspace.newMobilePairingSurface(inPane: paneID, focus: focusWorkspace) != nil else {
            manager.closeWorkspace(workspace, recordHistory: false)
            return nil
        }
        _ = workspace.closePanel(initialPanelID, force: true)
        return workspace
    }

    func proUpgradeWorkspaceExists(workspaceId: UUID) -> Bool {
        mainWindowContexts.values.contains { context in
            context.tabManager.tabs.contains { $0.id == workspaceId }
        } || (tabManager?.tabs.contains { $0.id == workspaceId } == true)
    }

    @discardableResult
    func focusProUpgradeWorkspace(workspaceId: UUID, url: URL) -> Bool {
        guard BrowserAvailabilitySettings.isEnabled() else { return false }
        guard let (context, workspace) = proUpgradeWorkspaceContext(workspaceId: workspaceId) else {
            return false
        }
        guard let window = resolvedWindow(for: context) else {
            return false
        }
        guard focusWindowForAppActivation(window, reason: .workspaceCreation) else {
            return false
        }
        context.tabManager.selectedTabId = workspace.id
        guard let browserPanel = workspace.focusedSurfaceId.flatMap({ workspace.browserPanel(for: $0) })
            ?? workspace.panels.values.compactMap({ $0 as? BrowserPanel }).first else {
            return false
        }
        workspace.focusPanel(browserPanel.id)
        browserPanel.navigate(to: url)
        browserPanel.requestExplicitWebViewFocus()
        context.tabManager.rememberFocusedSurface(tabId: workspace.id, surfaceId: browserPanel.id)
        return true
    }

    private func performNewWorkspaceCreationAction(
        initialSurface: NewWorkspaceInitialSurface,
        preferredTabManager: TabManager?,
        event: NSEvent?,
        placementOverride: WorkspacePlacement? = nil,
        debugSource: String,
        title: String? = nil,
        initialBrowserURL: URL? = nil,
        initialBrowserOmnibarVisible: Bool = true,
        initialBrowserTransparentBackground: Bool = false,
        applyCreationTitleAsCustomTitle: Bool = true,
        focusInitialBrowserAddressBarOnCreate: Bool = true,
        createdWorkspaceHandler: ((Workspace) -> Void)? = nil,
        skipConfiguredAction: Bool = false,
        runsCustomConfiguredAction: Bool = false,
        forceLocal: Bool = false,
        inheritWorkingDirectoryOverride: Bool? = nil
    ) -> Bool {
        // `runsCustomConfiguredAction` narrows `skipConfiguredAction`: the
        // caller keeps its own plain workspace when the configured action is
        // the built-in default, and yields only to a custom one.
        let runsConfiguredAction: (MainWindowContext?) -> Bool = { context in
            guard skipConfiguredAction else { return true }
            guard runsCustomConfiguredAction,
                  let action = context?.cmuxConfigStore?.resolvedNewWorkspaceAction() else { return false }
            if case .builtIn(.newWorkspace) = action.action { return false }
            return true
        }
        let preferredContext = preferredTabManager.flatMap { mainWindowContext(for: $0) }
        let livePreferredContext: MainWindowContext? = {
            guard let preferredContext else { return nil }
            guard resolvedWindow(for: preferredContext) != nil else {
                discardOrphanedMainWindowContext(preferredContext)
                return nil
            }
            return preferredContext
        }()

        if mainWindowContexts.isEmpty && livePreferredContext == nil {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "fallback_new_window",
                source: debugSource,
                reason: "no_main_windows",
                event: event,
                chosenContext: nil
            )
#endif
            let windowId = createMainWindow()
            if let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }) {
                let initialWorkspace = context.tabManager.selectedWorkspace
                switch initialSurface {
                case .terminal:
                    if runsConfiguredAction(context) {
                        _ = executeConfiguredNewWorkspaceActionIfAvailable(
                            in: context,
                            debugSource: debugSource,
                            replacingInitialWorkspace: initialWorkspace
                        )
                    }
                case .browser:
                    // The fresh window boots with a terminal workspace; add the
                    // browser workspace and close that initial one so the
                    // action's result matches the no-window case for terminals.
                    guard let workspace = context.tabManager.addWorkspaceIfActive(
                        title: title,
                        initialSurface: .browser,
                        initialBrowserURL: initialBrowserURL,
                        initialBrowserOmnibarVisible: initialBrowserOmnibarVisible,
                        initialBrowserTransparentBackground: initialBrowserTransparentBackground,
                        applyCreationTitleAsCustomTitle: applyCreationTitleAsCustomTitle
                    ) else { return false }
                    closeInitialWorkspaceIfNeeded(
                        initialWorkspaceId: initialWorkspace?.id,
                        in: context
                    )
                    createdWorkspaceHandler?(workspace)
                    if focusInitialBrowserAddressBarOnCreate {
                        focusInitialBrowserAddressBar(in: workspace)
                    }
                case .cloudVMLoading:
                    guard let workspace = context.tabManager.addWorkspaceIfActive(initialSurface: .cloudVMLoading) else {
                        return false
                    }
                    closeInitialWorkspaceIfNeeded(
                        initialWorkspaceId: initialWorkspace?.id,
                        in: context
                    )
                    context.tabManager.setPinned(workspace, pinned: true)
                }
            }
            return true
        }

        let context = livePreferredContext
            ?? preferredMainWindowContextForWorkspaceCreation(event: event, debugSource: debugSource)

        // A configured action is an explicit override for New Workspace. Resolve
        // it before the remote fallback so a custom action (for example a named
        // workspace layout) keeps its existing meaning on a selected mirror.
        // The built-in `.newWorkspace` action is the default and deliberately
        // continues through the remote route below.
        let configuredNewWorkspaceAction = initialSurface == .terminal && runsConfiguredAction(context)
            ? context?.cmuxConfigStore?.resolvedNewWorkspaceAction()
            : nil
        let hasCustomConfiguredNewWorkspaceAction: Bool = {
            guard let action = configuredNewWorkspaceAction else { return false }
            if case .builtIn(.newWorkspace) = action.action { return false }
            return true
        }()

        // An explicit placement override is the caller's own decision about
        // where the workspace lands, so it outranks the selection-derived group
        // target: `createWorkspaceInGroup` takes a group placement instead and
        // would drop the override, filing a sidebar empty-area double-click
        // into the selected workspace's group rather than after the last row.
        let workspaceGroupTarget = placementOverride == nil
            ? context.flatMap { workspaceGroupNewWorkspaceTarget(in: $0) }
            : nil

        if hasCustomConfiguredNewWorkspaceAction,
           let context,
           executeConfiguredNewWorkspaceActionIfAvailable(
               in: context,
               debugSource: debugSource,
               workspaceGroupTarget: workspaceGroupTarget,
               appendsToEnd: placementOverride == .end
           ) {
            return true
        }

        // On a remote-tmux mirror workspace, a new terminal workspace means
        // "create a new tmux session on that workspace's host" — route it to the
        // remote and mirror it back instead of creating a local workspace. The
        // browser variant always stays local, and `forceLocal` (the "New Local
        // Workspace" command) is the explicit escape hatch for opening local work
        // alongside mirrors. `skipConfiguredAction` only preserves the primary
        // Cmd+N/File menu behavior on ordinary local windows.
        if initialSurface == .terminal,
           !forceLocal,
           let context,
           !hasCustomConfiguredNewWorkspaceAction,
           remoteTmuxController.handleNewWorkspaceRequested(in: context.tabManager) {
            return true
        }

        // The configured new-workspace action is the user's override for the
        // plain New Workspace behavior; the browser variant keeps its own
        // fixed semantics and skips it.
        if initialSurface == .terminal,
           !skipConfiguredAction,
           !hasCustomConfiguredNewWorkspaceAction,
           let context,
           executeConfiguredNewWorkspaceActionIfAvailable(
               in: context,
               debugSource: debugSource,
               workspaceGroupTarget: workspaceGroupTarget,
               appendsToEnd: placementOverride == .end
           ) {
            return true
        }

        if let context, let workspaceGroupTarget {
            guard let workspace = context.tabManager.createWorkspaceInGroup(
                groupId: workspaceGroupTarget.groupId,
                placement: workspaceGroupTarget.placement,
                referenceWorkspaceId: workspaceGroupTarget.referenceWorkspaceId,
                initialSurface: initialSurface,
                title: title,
                initialBrowserURL: initialBrowserURL,
                initialBrowserOmnibarVisible: initialBrowserOmnibarVisible,
                initialBrowserTransparentBackground: initialBrowserTransparentBackground,
                applyCreationTitleAsCustomTitle: applyCreationTitleAsCustomTitle,
                inheritWorkingDirectory: inheritWorkingDirectoryOverride
            ) else {
                return false
            }
            createdWorkspaceHandler?(workspace)
            if initialSurface == .browser, focusInitialBrowserAddressBarOnCreate {
                focusInitialBrowserAddressBar(in: workspace)
            }
            return true
        }

        if let preferredTabManager,
           preferredContext == nil || livePreferredContext != nil {
            guard let workspace = preferredTabManager.addWorkspaceIfActive(
                title: title,
                initialSurface: initialSurface,
                initialBrowserURL: initialBrowserURL,
                initialBrowserOmnibarVisible: initialBrowserOmnibarVisible,
                initialBrowserTransparentBackground: initialBrowserTransparentBackground,
                inheritWorkingDirectory: inheritWorkingDirectoryOverride ?? true,
                placementOverride: placementOverride,
                applyCreationTitleAsCustomTitle: applyCreationTitleAsCustomTitle
            ) else { return false }
            createdWorkspaceHandler?(workspace)
            if initialSurface == .browser, focusInitialBrowserAddressBarOnCreate {
                focusInitialBrowserAddressBar(in: workspace)
            }
            return true
        }

        if let workspace = addWorkspaceInPreferredMainWindow(
            title: title,
            initialSurface: initialSurface,
            initialBrowserURL: initialBrowserURL,
            initialBrowserOmnibarVisible: initialBrowserOmnibarVisible,
            initialBrowserTransparentBackground: initialBrowserTransparentBackground,
            placementOverride: placementOverride,
            applyCreationTitleAsCustomTitle: applyCreationTitleAsCustomTitle,
            inheritWorkingDirectory: inheritWorkingDirectoryOverride ?? true,
            event: event,
            debugSource: debugSource
        ) {
            createdWorkspaceHandler?(workspace)
            if initialSurface == .browser, focusInitialBrowserAddressBarOnCreate {
                focusInitialBrowserAddressBar(in: workspace)
            }
        } else {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "fallback_new_window",
                source: debugSource,
                reason: "workspace_creation_returned_nil",
                event: event,
                chosenContext: nil
            )
#endif
            openNewMainWindow(nil)
        }
        return true
    }

    private func proUpgradeWorkspaceContext(workspaceId: UUID) -> (MainWindowContext, Workspace)? {
        for context in mainWindowContexts.values {
            if let workspace = context.tabManager.tabs.first(where: { $0.id == workspaceId }) {
                return (context, workspace)
            }
        }
        if let tabManager,
           let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }),
           let context = mainWindowContexts.values.first(where: { $0.tabManager === tabManager }) {
            return (context, workspace)
        }
        return nil
    }

    /// Routes first focus of a freshly created browser-initial workspace into
    /// the address bar so the user can type a URL immediately.
    private func focusInitialBrowserAddressBar(in workspace: Workspace) {
        guard let browserPanel = workspace.focusedSurfaceId.flatMap({ workspace.browserPanel(for: $0) })
            ?? workspace.panels.values.compactMap({ $0 as? BrowserPanel }).first else {
            return
        }
        workspace.focusPanel(browserPanel.id)
        focusBrowserAddressBar(in: browserPanel)
    }

    private func focusInitialBrowserWebView(in workspace: Workspace) {
        guard let browserPanel = workspace.focusedSurfaceId.flatMap({ workspace.browserPanel(for: $0) })
            ?? workspace.panels.values.compactMap({ $0 as? BrowserPanel }).first else {
            return
        }
        workspace.focusPanel(browserPanel.id)
        browserPanel.requestExplicitWebViewFocus()
        workspace.owningTabManager?.rememberFocusedSurface(tabId: workspace.id, surfaceId: browserPanel.id)
    }

    @discardableResult
    func performCloudVMAction(
        tabManager preferredTabManager: TabManager? = nil,
        preferredWindow: NSWindow? = nil,
        debugSource: String = "cloudVM",
        onCompletion: ((CloudVMActionLauncher.Completion) -> Void)? = nil
    ) -> Bool {
        // `DisableCloud` (MDM): the shared chokepoint for every Cloud entry —
        // the surface tab bar button, `cmux.json` actions, the plus and
        // workspace-group menus, the Base pane's Retry, and
        // `workspace.cloud_vm_open` — mirroring the mobile-connect twin.
        // Refusing here leaves no pinned loading workspace and no failure
        // dialog behind.
        guard ManagedCloudPolicy.isEnabled, CloudMachinesFeature.isEnabled else {
#if DEBUG
            cmuxDebugLog("cloudVM.blocked_managed_policy source=\(debugSource)")
#endif
            NSSound.beep()
            return false
        }
        let authState = CloudVMPanelAuthState.resolve(
            isAuthenticated: auth?.accountFlow.isAuthenticated == true,
            isWorkingOnAuth: auth?.accountFlow.isWorkingOnAuth == true
        )
        guard authState.allowsAuthenticatedOperation else {
            _ = performAccountSignInWorkspaceAction(
                preferredWindow: preferredWindow,
                debugSource: "\(debugSource).auth"
            )
            return false
        }
        let context = preferredTabManager.flatMap { mainWindowContext(for: $0) }
            ?? preferredWindow.flatMap { contextForMainWindow($0) }
            ?? preferredMainWindowContextForWorkspaceCreation(event: nil, debugSource: debugSource)
        guard let context else {
            NSSound.beep()
            return false
        }
        let socketPath = TerminalController.shared.activeSocketPath(
            preferredPath: SocketControlSettings.socketPath()
        )
        let workspaceTitle = String(localized: "workspace.cloudVM.defaultTitle", defaultValue: "Cloud VM")
        let existingWorkspace = existingCloudVMWorkspace(in: context.tabManager)
        let workspace: Workspace
        if let existingWorkspace {
            workspace = existingWorkspace
            context.tabManager.selectedTabId = workspace.id
            context.tabManager.setPinned(workspace, pinned: true)
            if let loadingPanel = workspace.panels.values.first(where: { $0.panelType == .cloudVMLoading }) as? CloudVMLoadingPanel {
                if !loadingPanel.hasFailed {
                    onCompletion?(CloudVMActionLauncher.Completion(terminationStatus: 0, output: "", workspaceId: workspace.id))
                    return true
                }
            } else {
                onCompletion?(CloudVMActionLauncher.Completion(terminationStatus: 0, output: "", workspaceId: workspace.id))
                return true
            }
        } else {
            guard let createdWorkspace = context.tabManager.addWorkspaceIfActive(
                title: workspaceTitle,
                titleSource: .auto,
                initialSurface: .cloudVMLoading,
                inheritWorkingDirectory: false,
                select: true,
                autoWelcomeIfNeeded: false
            ) else { return false }
            workspace = createdWorkspace
            context.tabManager.setPinned(workspace, pinned: true)
            // First Base is a real choice (screen or shell-only), so ask before
            // provisioning. Once Base exists the open reuses it and no sheet
            // appears; if the fleet can't be read, open directly and let the
            // CLI report the real error in the loading panel.
            let launchWindow = resolvedWindow(for: context) ?? preferredWindow
            let tabManager = context.tabManager
            Task { @MainActor [weak self] in
                guard let self else { return }
                let page = await Self.cloudVMFleetPage()
                // A Base whose delete is in flight is gone to the person: offer a new one.
                let deleting = MachineDeleteCoordinator.shared.hiddenMachineIDs
                if page?.vms.contains(where: { $0.base != nil && !deleting.contains($0.id) }) != false {
                    _ = self.launchCloudVMBaseOpen(
                        workspace: workspace,
                        socketPath: socketPath,
                        preferredWindow: launchWindow,
                        arguments: ["vm", "base", "open", "--workspace", workspace.id.uuidString],
                        onCompletion: onCompletion
                    )
                    return
                }
                // Create hands the request to the shared create coordinator and the sheet
                // closes at once: the placeholder workspace's loading pane and the Machines
                // panel's pending row show Base coming up while the person keeps working (#11397).
                let model = NewMachineModel(
                    mode: .base(workspaceID: workspace.id),
                    plan: MachineSnapshotBuilder.planSnapshot(activeCount: page?.activeMachineCount ?? 0, limits: page?.limits),
                    memoryOptionsMb: page?.limits?.memoryOptionsMb ?? [],
                    lockedMemoryOptionsMb: page?.limits?.lockedMemoryOptionsMb,
                    memoryUpgradePlanId: page?.limits?.memoryUpgradePlanId,
                    memoryUpgradePlansByMb: page?.limits?.memoryUpgradePlansByMb,
                    submit: { [weak self] request in
                        guard let self else { return false }
                        return MachineCreateCoordinator.shared.start(request, cancellableLaunch: { [weak self] _, arguments, progress, completion in
                            guard let self else { return nil }
                            var cancellation: CloudVMActionLauncher.CancellationHandle?
                            let didStart = self.launchCloudVMBaseOpen(
                                workspace: workspace,
                                socketPath: socketPath,
                                preferredWindow: launchWindow,
                                arguments: arguments,
                                onProgress: progress,
                                onCancellationReady: { cancellation = $0 },
                                onCompletion: { result in
                                    completion(result)
                                    onCompletion?(result)
                                }
                            )
                            return didStart ? cancellation : nil
                        })
                    }
                )
                model.onFinished = { outcome in
                    guard outcome == .cancelled else { return }
                    // Nothing was provisioned: take the placeholder workspace back down.
                    tabManager.closeWorkspace(workspace, recordHistory: false)
                    onCompletion?(CloudVMActionLauncher.Completion(terminationStatus: 1, output: "", workspaceId: nil))
                }
                NewMachineSheetPresenter.shared.present(model: model, preferredWindow: launchWindow)
            }
            return true
        }
        return launchCloudVMBaseOpen(
            workspace: workspace,
            socketPath: socketPath,
            preferredWindow: resolvedWindow(for: context) ?? preferredWindow,
            arguments: ["vm", "base", "open", "--workspace", workspace.id.uuidString],
            onCompletion: onCompletion
        )
    }

    /// The fleet as `GET /api/vm` reports it; nil when signed out or unreachable.
    private static func cloudVMFleetPage() async -> VMListPage? {
        guard let client = VMClient.shared else { return nil }
        return try? await client.listPage()
    }

    /// Runs `cmux vm base open …` against `workspace`'s loading panel: the one
    /// place the Base open CLI is launched, whether the sheet or a plain open
    /// triggered it. Failures land in the loading panel and in `onCompletion`.
    @discardableResult
    private func launchCloudVMBaseOpen(
        workspace: Workspace,
        socketPath: String,
        preferredWindow: NSWindow?,
        arguments: [String],
        onProgress: (@MainActor (String) -> Void)? = nil,
        onCancellationReady: ((CloudVMActionLauncher.CancellationHandle) -> Void)? = nil,
        onCompletion: ((CloudVMActionLauncher.Completion) -> Void)?
    ) -> Bool {
        if let loadingPanel = workspace.panels.values.first(where: { $0.panelType == .cloudVMLoading }) as? CloudVMLoadingPanel {
            loadingPanel.resetLoading()
        }
        let didStart = CloudVMActionLauncher.shared.start(
            socketPath: socketPath,
            preferredWindow: preferredWindow,
            arguments: arguments,
            presentsFailureAlert: false,
            environmentOverrides: [
                "CMUX_CLOUD_ATTACH_RETRY_LIMIT": "12",
                "CMUX_CLOUD_ATTACH_RETRY_DELAY_SECONDS": "2",
            ],
            onCancellationReady: onCancellationReady,
            onOutput: onProgress,
            onCompletion: { completion in
                if !completion.succeeded,
                   let loadingPanel = workspace.panels.values.first(where: { $0.panelType == .cloudVMLoading }) as? CloudVMLoadingPanel {
                    loadingPanel.showFailure(completion.output)
                }
                onCompletion?(completion)
            }
        )
        if !didStart,
           let loadingPanel = workspace.panels.values.first(where: { $0.panelType == .cloudVMLoading }) as? CloudVMLoadingPanel {
            loadingPanel.showFailure(String(
                localized: "panel.cloudVM.loading.failed.launch",
                defaultValue: "Cloud VM command could not be launched."
            ))
        }
        return didStart
    }

    private func existingCloudVMWorkspace(in tabManager: TabManager) -> Workspace? {
        tabManager.tabs.first { workspace in
            if workspace.panels.values.contains(where: { $0.panelType == .cloudVMLoading }) {
                return true
            }
            // Base opened through the cmux-tui daemon: the pane owns the session, so the
            // workspace carries a binding instead of a remote configuration.
            if workspace.cloudVMBinding?.isBase == true {
                return true
            }
            guard let remote = workspace.remoteConfiguration else { return false }
            return remote.persistentDaemonSlot == "cmux-default-freestyle-sshd-v1" &&
                remote.managedCloudVMID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
    }

    @discardableResult
    func performCurrentCloudVMCommand(
        _ command: CurrentCloudVMCommand,
        tabManager preferredTabManager: TabManager? = nil,
        preferredWindow: NSWindow? = nil,
        debugSource: String = "cloudVM.current"
    ) -> Bool {
        guard CloudMachinesFeature.isEnabled else { return false }
        let authState = CloudVMPanelAuthState.resolve(
            isAuthenticated: auth?.accountFlow.isAuthenticated == true,
            isWorkingOnAuth: auth?.accountFlow.isWorkingOnAuth == true
        )
        guard authState.allowsAuthenticatedOperation else {
            _ = performAccountSignInWorkspaceAction(
                preferredWindow: preferredWindow,
                debugSource: "\(debugSource).auth"
            )
            return false
        }
        let context = contextForCloudVMCommand(
            preferredTabManager: preferredTabManager,
            preferredWindow: preferredWindow,
            debugSource: debugSource
        )
        guard let context else {
            NSSound.beep()
            return false
        }
        guard commandPaletteCloudCapabilityAllows(
            commandId: command.commandPaletteID,
            tabManager: context.tabManager,
            preferredWindow: resolvedWindow(for: context) ?? preferredWindow
        ) else {
            NSSound.beep()
            return false
        }
        guard let vmId = currentCloudVMId(tabManager: context.tabManager) else {
            presentCloudVMNotice(
                title: String(localized: "command.cloudVM.current.missing.title", defaultValue: "No Cloud VM Selected"),
                message: String(localized: "command.cloudVM.current.missing.message", defaultValue: "Select a Cloud VM workspace first, then retry this command."),
                preferredWindow: resolvedWindow(for: context) ?? preferredWindow
            )
            return false
        }
        if case .fork = command {
            // Same pending "Fork of …" row and reserved workspace as the sidebar's Fork.
            return NewMachineSheetPresenter.shared.startFork(
                sourceMachineID: vmId,
                sourceName: nil,
                preferredWindow: resolvedWindow(for: context) ?? preferredWindow
            )
        }
        let socketPath = TerminalController.shared.activeSocketPath(
            preferredPath: SocketControlSettings.socketPath()
        )
        return CloudVMActionLauncher.shared.start(
            socketPath: socketPath,
            preferredWindow: resolvedWindow(for: context) ?? preferredWindow,
            arguments: command.arguments(vmId: vmId),
            successTitle: command.successTitle,
            presentOutputOnSuccess: command.presentOutputOnSuccess
        )
    }

    @discardableResult
    func performCloudVMRestoreCommand(
        tabManager preferredTabManager: TabManager? = nil,
        preferredWindow: NSWindow? = nil,
        debugSource: String = "cloudVM.restore"
    ) -> Bool {
        guard CloudMachinesFeature.isEnabled else { return false }
        let authState = CloudVMPanelAuthState.resolve(
            isAuthenticated: auth?.accountFlow.isAuthenticated == true,
            isWorkingOnAuth: auth?.accountFlow.isWorkingOnAuth == true
        )
        guard authState.allowsAuthenticatedOperation else {
            _ = performAccountSignInWorkspaceAction(
                preferredWindow: preferredWindow,
                debugSource: "\(debugSource).auth"
            )
            return false
        }
        let context = contextForCloudVMCommand(
            preferredTabManager: preferredTabManager,
            preferredWindow: preferredWindow,
            debugSource: debugSource
        )
        guard let context else {
            NSSound.beep()
            return false
        }
        let window = resolvedWindow(for: context) ?? preferredWindow
        guard commandPaletteCloudCapabilityAllows(
            commandId: ContentView.commandPaletteCloudRestoreCommandId,
            tabManager: context.tabManager,
            preferredWindow: window
        ) else {
            NSSound.beep()
            return false
        }
        guard let snapshotId = promptForCloudVMSnapshotId(preferredWindow: window) else {
            return false
        }
        let socketPath = TerminalController.shared.activeSocketPath(
            preferredPath: SocketControlSettings.socketPath()
        )
        return CloudVMActionLauncher.shared.start(
            socketPath: socketPath,
            preferredWindow: window,
            arguments: ["vm", "restore", snapshotId],
            successTitle: String(localized: "command.cloudVM.restore.result.title", defaultValue: "Cloud VM Restored"),
            presentOutputOnSuccess: true
        )
    }

    /// Resolves a Cloud palette action to the window that opened the palette.
    /// The tab manager takes precedence so a secondary window cannot fall back
    /// to another window's selected workspace.
    func contextForCloudVMCommand(
        preferredTabManager: TabManager?,
        preferredWindow: NSWindow?,
        debugSource: String
    ) -> MainWindowContext? {
        preferredTabManager.flatMap { mainWindowContext(for: $0) }
            ?? preferredWindow.flatMap { contextForMainWindow($0) }
            ?? preferredMainWindowContextForWorkspaceCreation(event: nil, debugSource: debugSource)
    }

    enum CurrentCloudVMCommand {
        case status
        case fork
        case snapshot
        case ports
        case tools
        case handoff
        case promoteTemplate

        var successTitle: String {
            switch self {
            case .status:
                return String(localized: "command.cloudVM.status.result.title", defaultValue: "Cloud VM Status")
            case .fork:
                return String(localized: "command.cloudVM.fork.result.title", defaultValue: "Cloud VM Forked")
            case .snapshot:
                return String(localized: "command.cloudVM.snapshot.result.title", defaultValue: "Cloud VM Checkpoint")
            case .ports:
                return String(localized: "command.cloudVM.ports.result.title", defaultValue: "Cloud VM Ports")
            case .tools:
                return String(localized: "command.cloudVM.tools.result.title", defaultValue: "Cloud VM Tools")
            case .handoff:
                return String(localized: "command.cloudVM.handoff.result.title", defaultValue: "Cloud VM Handoff")
            case .promoteTemplate:
                return String(localized: "command.cloudVM.template.result.title", defaultValue: "Cloud VM Template")
            }
        }

        var presentOutputOnSuccess: Bool {
            switch self {
            case .fork:
                return false
            case .status, .snapshot, .ports, .tools, .handoff, .promoteTemplate:
                return true
            }
        }

        @MainActor var commandPaletteID: String {
            switch self {
            case .fork: return ContentView.commandPaletteCloudForkCommandId
            case .snapshot: return ContentView.commandPaletteCloudSnapshotCommandId
            case .ports: return ContentView.commandPaletteCloudPortsCommandId
            case .tools: return ContentView.commandPaletteCloudToolsCommandId
            case .handoff: return ContentView.commandPaletteCloudHandoffCommandId
            case .promoteTemplate: return ContentView.commandPaletteCloudPromoteTemplateCommandId
            case .status: return ContentView.commandPaletteCloudStatusCommandId
            }
        }

        func arguments(vmId: String) -> [String] {
            switch self {
            case .status:
                return ["vm", "status", vmId]
            case .fork:
                return ["vm", "fork", vmId]
            case .snapshot:
                return ["vm", "snapshot", vmId]
            case .ports:
                return ["vm", "ports", vmId]
            case .tools:
                return ["vm", "tools", vmId]
            case .handoff:
                return ["vm", "handoff", vmId]
            case .promoteTemplate:
                return ["vm", "promote-template", vmId]
            }
        }
    }

    /// Closes every workspace attached to a Cloud VM that no longer exists.
    /// Deleting a machine from the Cloud panel otherwise leaves a "Connected"
    /// workspace behind that can never reconnect.
    func closeWorkspaces(forManagedCloudVMID vmID: String) {
        let target = vmID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return }
        closeLocalWorkspaces(forCloudVMID: target)
        // The sidebar's headless link to that machine has nothing left to talk to.
        CmuxTuiSurfaceProviderRegistry.shared.machineWasDeleted(target)
    }

    /// The local workspace attached to a cloud machine, through either transport: the
    /// legacy remote configuration or the cmux-tui binding. Base wins over other
    /// workspaces of the same machine.
    func workspace(forCloudVMID vmID: String) -> Workspace? {
        let target = vmID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return nil }
        let candidates = liveWorkspaceIdentityTabManagers(preferredTabManager: tabManager)
            .flatMap(\.tabs)
            .filter { $0.cloudVMID?.lowercased() == target }
        return candidates.first(where: { $0.cloudVMBinding?.isBase == true }) ?? candidates.first
    }

    /// The workspace that currently hosts a surface, across every window.
    func workspace(containingSurfaceID surfaceID: UUID) -> Workspace? {
        for manager in liveWorkspaceIdentityTabManagers(preferredTabManager: tabManager) {
            if let workspace = manager.tabs.first(where: { $0.panels[surfaceID] != nil }) {
                return workspace
            }
        }
        return nil
    }

    /// Why this Mac may no longer use Cloud; selects the detail shown on the
    /// panes that get disconnected.
    enum CloudVMAccessEndReason {
        case signOut
        case managedPolicy
    }

    /// Tear down every local Cloud VM attachment before the auth session is
    /// cleared. The VMs remain durable server-side, but no remote socket,
    /// reconnect command, closed-history entry, or in-flight CLI child may
    /// survive a signed-out account transition.
    func prepareCloudVMAccessForSignOut() {
        endCloudVMAccess(reason: .signOut)
    }

    /// The one teardown path for "this Mac may no longer use Cloud". Sign-out
    /// and the `DisableCloud` managed policy share it so neither can leave an
    /// attach entrypoint, closed-history record, launcher child, or managed
    /// VPN configuration behind.
    func endCloudVMAccess(reason: CloudVMAccessEndReason) {
        SurfaceCatalog.shared.cloudWorkspaceCreationCoordinator.cancelAll()
        CloudVMActionLauncher.shared.cancelAllForAuthTransition()
        let disconnectedDetail: String
        switch reason {
        case .signOut:
            disconnectedDetail = String(
                localized: "machines.signOut.disconnectedDetail",
                defaultValue: "Cloud VM access ended because cmux signed out."
            )
        case .managedPolicy:
            disconnectedDetail = String(
                localized: "machines.managedPolicy.disconnectedDetail",
                defaultValue: "Cloud VM access ended because your organization disabled cmux Cloud."
            )
        }

        for manager in liveWorkspaceIdentityTabManagers() {
            let cloudWorkspaces = manager.tabs.filter { workspace in
                workspace.isManagedCloudVMWorkspace ||
                    workspace.panels.values.contains { $0.panelType == .cloudVMLoading }
            }
            for workspace in cloudWorkspaces {
                // Clear the configuration first even when this is the only tab
                // in a manager (closeWorkspace intentionally refuses to remove
                // the final tab). This stops reconnect and proxy work immediately.
                workspace.disconnectRemoteConnection(
                    clearConfiguration: true,
                    disconnectedDetail: disconnectedDetail
                )
                if manager.tabs.count > 1 {
                    manager.closeWorkspace(workspace, recordHistory: false)
                } else {
                    workspace.withClosedPanelHistorySuppressed {
                        workspace.teardownAllPanels()
                    }
                }
            }
        }

        // A manually reopened closed-workspace snapshot is another attach
        // entrypoint; remove only Cloud VM records while preserving local tab
        // history for the next account/session.
        ClosedItemHistoryStore.shared.removeManagedCloudVMRecords()
        cloudWorkspaceOperationController?.cancelAll()
        cloudTunnelAccessDidEnd()
        NotificationCenter.default.post(name: .cmuxCloudVMAccessDidEnd, object: self)
        _ = saveSessionSnapshotUsingCachedProcessDetectedIndexes(
            includeScrollback: false,
            removeWhenEmpty: false
        )
    }

    private func currentCloudVMId(tabManager: TabManager) -> String? {
        guard let workspaceId = tabManager.selectedTabId,
              let workspace = tabManager.tabs.first(where: { $0.id == workspaceId }) else {
            return nil
        }
        return workspace.cloudVMID
    }

    private func promptForCloudVMSnapshotId(preferredWindow: NSWindow?) -> String? {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "command.cloudVM.restore.prompt.title", defaultValue: "Restore Cloud VM")
        alert.informativeText = String(localized: "command.cloudVM.restore.prompt.message", defaultValue: "Paste a checkpoint or snapshot id to restore.")
        alert.addButton(withTitle: String(localized: "common.restore", defaultValue: "Restore"))
        alert.addButton(withTitle: String(localized: "common.cancel", defaultValue: "Cancel"))
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 360, height: 24))
        field.placeholderString = String(localized: "command.cloudVM.restore.prompt.placeholder", defaultValue: "snapshot-id")
        alert.accessoryView = field
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return nil }
        let snapshotId = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return snapshotId.isEmpty ? nil : snapshotId
    }

    private func presentCloudVMNotice(title: String, message: String, preferredWindow: NSWindow?) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))
        if let preferredWindow {
            alert.beginSheetModal(for: preferredWindow, completionHandler: nil)
        } else {
            _ = alert.runModal()
        }
    }

    func mainWindowContext(for tabManager: TabManager) -> MainWindowContext? {
        mainWindowContexts.values.first(where: { $0.tabManager === tabManager })
    }

    private func executeConfiguredNewWorkspaceActionIfAvailable(
        in context: MainWindowContext,
        debugSource: String,
        replacingInitialWorkspace initialWorkspace: Workspace? = nil,
        workspaceGroupTarget: WorkspaceGroupNewWorkspaceTarget? = nil,
        appendsToEnd: Bool = false
    ) -> Bool {
        guard let cmuxConfigStore = context.cmuxConfigStore,
              let action = cmuxConfigStore.resolvedNewWorkspaceAction() else {
            return false
        }
        guard let window = resolvedWindow(for: context) else {
            discardOrphanedMainWindowContext(context)
            return false
        }
#if DEBUG
        cmuxDebugLog(
            "newWorkspace.configCommand source=\(debugSource) " +
            "action=\(action.id) windowId=\(String(context.windowId.uuidString.prefix(8)))"
        )
#endif
        let initialWorkspaceId = initialWorkspace?.id
        if let workspaceGroupTarget,
           case .builtIn(.newWorkspace) = action.action {
            return context.tabManager.createWorkspaceInGroup(
                groupId: workspaceGroupTarget.groupId,
                placement: workspaceGroupTarget.placement,
                referenceWorkspaceId: workspaceGroupTarget.referenceWorkspaceId
            ) != nil
        }

        // `appendsToEnd` is an explicit end-of-list placement (the sidebar
        // empty-area double-click). Configured actions create their workspace
        // at the default placement, so snapshot ids here and move the new one
        // to the end once the action has run.
        let beforeIds = (workspaceGroupTarget != nil || appendsToEnd)
            ? Set(context.tabManager.tabs.map(\.id))
            : nil
        var asyncObserverId: UUID?
        // Named workspace commands and inline workspace actions both create a
        // workspace, so both must retire the throwaway initial workspace.
        let actionCreatesWorkspace = action.workspaceCommandName != nil || action.action.inlineWorkspace != nil || action.action == .builtIn(.newAgentChat)
        let onExecuted: (() -> Void)? = (!actionCreatesWorkspace && workspaceGroupTarget == nil && !appendsToEnd) ? nil : { [weak self, weak context] in
            if appendsToEnd,
               let context,
               let beforeIds,
               let newlyCreatedId = context.tabManager.tabs.first(where: { !beforeIds.contains($0.id) })?.id {
                context.tabManager.reorderWorkspace(
                    tabId: newlyCreatedId,
                    toIndex: context.tabManager.tabs.count - 1
                )
            }
            if let context,
               let workspaceGroupTarget,
               let beforeIds {
                let afterIds = context.tabManager.tabs.map(\.id)
                var newlyCreatedId: UUID?
                for id in afterIds where !beforeIds.contains(id) {
                    context.tabManager.addWorkspaceToGroup(
                        workspaceId: id,
                        groupId: workspaceGroupTarget.groupId,
                        placement: workspaceGroupTarget.placement,
                        referenceWorkspaceId: workspaceGroupTarget.referenceWorkspaceId
                    )
                    newlyCreatedId = id
                    break
                }
                if newlyCreatedId == nil, case .builtIn(.cloudVM) = action.action {
                    asyncObserverId = ConfiguredGroupActionAsyncWorkspaceObserver.install(
                        tabManager: context.tabManager,
                        groupId: workspaceGroupTarget.groupId,
                        knownIds: Set(afterIds),
                        placement: workspaceGroupTarget.placement,
                        referenceWorkspaceId: workspaceGroupTarget.referenceWorkspaceId
                    )
                }
            }
            if actionCreatesWorkspace {
                self?.closeInitialWorkspaceIfNeeded(
                    initialWorkspaceId: initialWorkspaceId,
                    in: context
                )
            }
        }
        let onCloudVMCompletion: ((CloudVMActionLauncher.Completion) -> Void)? = workspaceGroupTarget == nil ? nil : { [weak context] completion in
            guard let context, let asyncObserverId else { return }
            ConfiguredGroupActionAsyncWorkspaceObserver.finishPending(
                tabManager: context.tabManager,
                observerId: asyncObserverId,
                workspaceId: completion.succeeded ? completion.workspaceId : nil
            )
        }
        return executeConfiguredCmuxAction(
            action,
            context: context,
            preferredWindow: window,
            onExecuted: onExecuted,
            onCloudVMCompletion: onCloudVMCompletion,
            destination: CloudWorkspaceGroupDestination(
                tabManager: context.tabManager,
                groupId: workspaceGroupTarget?.groupId,
                placement: workspaceGroupTarget?.placement ?? .end,
                referenceWorkspaceId: workspaceGroupTarget?.referenceWorkspaceId,
                initialWorkspaceId: initialWorkspaceId
            )
        )
    }

    func workspaceGroupNewWorkspaceTarget(in context: MainWindowContext) -> WorkspaceGroupNewWorkspaceTarget? {
        let tabManager = context.tabManager
        guard let selectedWorkspaceId = tabManager.selectedTabId,
              let selectedWorkspace = tabManager.tabs.first(where: { $0.id == selectedWorkspaceId }),
              let groupId = selectedWorkspace.groupId,
              let group = tabManager.workspaceGroups.first(where: { $0.id == groupId }) else {
            return nil
        }
        let anchorCwd = group.liveAnchorWorkspaceId
            .flatMap { anchorId in
                tabManager.tabs.first(where: { $0.id == anchorId })?.currentDirectory
            }
        let configured = context.cmuxConfigStore?.resolveWorkspaceGroupConfig(forCwd: anchorCwd)?.newWorkspacePlacement
        return WorkspaceGroupNewWorkspaceTarget(
            groupId: groupId,
            referenceWorkspaceId: selectedWorkspaceId,
            placement: configured
                ?? UserDefaultsSettingsClient(defaults: .standard).value(for: SettingCatalog().workspaceGroups.newWorkspacePlacement)
        )
    }

    private func closeInitialWorkspaceIfNeeded(
        initialWorkspaceId: UUID?,
        in context: MainWindowContext?
    ) {
        guard let initialWorkspaceId,
              let context,
              context.tabManager.tabs.count > 1,
              let initialWorkspace = context.tabManager.tabs.first(where: { $0.id == initialWorkspaceId }),
              context.tabManager.selectedWorkspace?.id != initialWorkspaceId else {
            return
        }
        context.tabManager.closeWorkspace(initialWorkspace, recordHistory: false)
    }

    /// Shows the "Open Folder" panel and creates a workspace for the selected directory.
    /// Called from both the SwiftUI menu and `handleCustomShortcut`.
    func showOpenFolderPanel(
        preferredWindow: NSWindow? = nil,
        tabManager preferredTabManager: TabManager? = nil
    ) {
        guard commandPaletteCloudCapabilityAllows(
            commandId: "palette.openFolder",
            tabManager: preferredTabManager,
            preferredWindow: preferredWindow
        ) else {
            NSSound.beep()
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        // Surface the system "New Folder" button so the user can create a
        // directory and immediately open it as a workspace.
        panel.canCreateDirectories = true
        panel.title = String(localized: "menu.file.openFolder.panelTitle", defaultValue: "Open Folder")
        panel.prompt = String(localized: "menu.file.openFolder.panelPrompt", defaultValue: "Open")
        // Seed the panel with the active workspace's directory. Use the shared
        // main-window resolver so this works even when an auxiliary window is key.
        // app.defaultWorkspacePath, when set to an existing folder, wins.
        let context = preferredTabManager.flatMap { mainWindowContext(for: $0) }
            ?? preferredWindow.flatMap { contextForMainWindow($0) }
            ?? preferredMainWindowContextForWorkspaceCreation(debugSource: "openFolderPanel.seed")
        if let startDirectory = OpenFolderPanelStartDirectory().resolve(
            configuredPath: AppCatalogSection().defaultWorkspacePath.value(in: .standard),
            workspaceDirectory: context?.tabManager.selectedWorkspace?.currentDirectory
        ) {
            panel.directoryURL = startDirectory
        }
        if panel.runModal() == .OK, let url = panel.url {
            openWorkspaceForExternalDirectory(
                workingDirectory: url.path,
                debugSource: "shortcut.openFolder"
            )
        }
    }

    @discardableResult
    func openDirectoryInInlineVSCode(
        _ directoryURL: URL,
        tabManager preferredTabManager: TabManager? = nil
    ) -> Bool {
        guard commandPaletteCloudCapabilityAllows(
            commandId: "palette.openFolderInVSCodeInline",
            tabManager: preferredTabManager
        ) else {
            NSSound.beep()
            return false
        }
        guard let vscodeApplicationURL = TerminalDirectoryOpenTarget.vscodeInline.applicationURL() else {
            return false
        }

        let targetTabManager = preferredTabManager
            ?? preferredMainWindowContextForWorkspaceCreation(debugSource: "inlineVSCode.open.target")?.tabManager
        guard let targetTabManager else {
            return false
        }

        guard let targetWorkspaceId = targetTabManager.selectedWorkspace?.id
            ?? targetTabManager.tabs.first?.id
            ?? targetTabManager.addWorkspaceIfActive(select: true)?.id else {
            return false
        }
        let normalizedDirectoryURL = directoryURL.standardizedFileURL

        VSCodeServeWebController.shared.ensureServeWebURL(vscodeApplicationURL: vscodeApplicationURL) { serveWebURL in
            guard let serveWebURL,
                  let openFolderURL = VSCodeServeWebURLBuilder.openFolderURL(
                      baseWebUIURL: serveWebURL,
                      directoryPath: normalizedDirectoryURL.path
                  ) else {
                NSSound.beep()
                return
            }

            guard targetTabManager.openBrowser(
                inWorkspace: targetWorkspaceId,
                url: openFolderURL,
                preferSplitRight: true
            ) != nil else {
                NSSound.beep()
                return
            }
        }

        return true
    }

    func showOpenFolderInInlineVSCodePanel(tabManager preferredTabManager: TabManager? = nil) {
        guard commandPaletteCloudCapabilityAllows(
            commandId: "palette.openFolderInVSCodeInline",
            tabManager: preferredTabManager
        ) else {
            NSSound.beep()
            return
        }
        guard TerminalDirectoryOpenTarget.vscodeInline.isAvailable() else {
            NSSound.beep()
            return
        }

        let targetTabManager = preferredTabManager
            ?? preferredMainWindowContextForWorkspaceCreation(debugSource: "inlineVSCode.panel.target")?.tabManager
        guard let targetTabManager else {
            NSSound.beep()
            return
        }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        // Surface the system "New Folder" button so a fresh directory can be
        // created and opened in VS Code in one step.
        panel.canCreateDirectories = true
        panel.title = String(
            localized: "menu.file.openFolderInVSCodeInline.panelTitle",
            defaultValue: "Open Folder in VS Code (Inline)"
        )
        panel.prompt = String(
            localized: "menu.file.openFolderInVSCodeInline.panelPrompt",
            defaultValue: "Open in VS Code"
        )
        if let cwd = targetTabManager.selectedWorkspace?.currentDirectory,
           !cwd.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: cwd)
        }

        if panel.runModal() == .OK,
           let url = panel.url,
           !openDirectoryInInlineVSCode(url, tabManager: targetTabManager) {
            NSSound.beep()
        }
    }

    @objc func openWindow(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        openFromServicePasteboard(pasteboard, target: .window, error: error)
    }

    @objc func openTab(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        openFromServicePasteboard(pasteboard, target: .workspace, error: error)
    }

    private enum ServiceOpenTarget {
        case window
        case workspace
    }

    private func openFromServicePasteboard(
        _ pasteboard: NSPasteboard,
        target: ServiceOpenTarget,
        error: AutoreleasingUnsafeMutablePointer<NSString>
    ) {
        let pathURLs = servicePathURLs(from: pasteboard)
        guard !pathURLs.isEmpty else {
            error.pointee = Self.serviceErrorNoPath
            return
        }

        let directories = externalOpenDirectories(from: pathURLs)
        guard !directories.isEmpty else {
            error.pointee = Self.serviceErrorNoPath
            return
        }

        prepareForExplicitOpenIntentAtStartup()
        for directory in directories {
            switch target {
            case .window:
                _ = createMainWindow(initialWorkingDirectory: directory)
            case .workspace:
                openWorkspaceFromService(workingDirectory: directory)
            }
        }
    }

    private func servicePathURLs(from pasteboard: NSPasteboard) -> [URL] {
        let pathURLs = PasteboardFileURLReader.fileURLs(from: pasteboard)
        if !pathURLs.isEmpty {
            return pathURLs
        }

        if let raw = pasteboard.string(forType: .string), !raw.isEmpty {
            return raw
                .split(whereSeparator: \.isNewline)
                .map { line in
                    let text = String(line).trimmingCharacters(in: .whitespacesAndNewlines)
                    if let fileURL = URL(string: text), fileURL.isFileURL {
                        return fileURL
                    }
                    return URL(fileURLWithPath: text)
                }
        }

        return []
    }

    private func openWorkspaceFromService(workingDirectory: String) {
        openWorkspaceForExternalDirectory(
            workingDirectory: workingDirectory,
            debugSource: "service.openTab"
        )
    }

    func prepareForExplicitOpenIntentAtStartup() {
        didHandleExplicitOpenIntentAtStartup = true
        if !didAttemptStartupSessionRestore {
            startupSessionSnapshot = nil
            didAttemptStartupSessionRestore = true
            // Explicit open intent cancels restore; deferred links cannot gain targets.
            flushPendingStartupNavigationURLRequests()
        }
    }

    private func externalOpenDirectories(from urls: [URL]) -> [String] {
        // LaunchServices can surface the running app bundle on relaunch; ignore self paths so
        // they do not get treated as explicit folder opens and suppress session restore.
        FinderServicePathResolver.orderedUniqueDirectories(
            from: urls.filter { $0.isFileURL },
            excludingDescendantsOf: [Bundle.main.bundleURL]
        ).filter {
            !SessionPersistencePolicy.isCmuxCrashStoragePath($0)
        }
    }

    private func externalOpenFileURLs(from urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        var fileURLs: [URL] = []
        for url in urls where url.isFileURL && !externalOpenURLIsDirectory(url) {
            let standardized = url.standardizedFileURL.resolvingSymlinksInPath()
            guard !externalOpenURLIsDescendantOfCurrentBundle(standardized) else { continue }
            guard !SessionPersistencePolicy.isCmuxCrashStorageURL(standardized) else { continue }
            let path = standardized.path(percentEncoded: false)
            guard seen.insert(path).inserted else { continue }
            fileURLs.append(url.standardizedFileURL)
        }
        return fileURLs
    }

    private func externalOpenURLIsDirectory(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        if url.hasDirectoryPath {
            return true
        }
        return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    private func externalOpenURLIsDescendantOfCurrentBundle(_ url: URL) -> Bool {
        let pathComponents = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let bundleComponents = Bundle.main.bundleURL.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        guard pathComponents.count >= bundleComponents.count else { return false }
        return Array(pathComponents.prefix(bundleComponents.count)) == bundleComponents
    }

    private func openWorkspaceForExternalDirectory(
        workingDirectory: String,
        debugSource: String
    ) {
        if addWorkspaceInPreferredMainWindow(
            workingDirectory: workingDirectory,
            shouldBringToFront: true,
            debugSource: debugSource
        ) != nil {
            return
        }
        _ = createMainWindow(initialWorkingDirectory: workingDirectory)
    }

    private func openTerminalDefaultFileRequest(
        _ request: TerminalDefaultFileOpenRequest,
        debugSource: String
    ) {
        if addWorkspaceInPreferredMainWindow(
            workingDirectory: request.workingDirectory,
            initialTerminalInput: request.initialInput,
            shouldBringToFront: true,
            debugSource: debugSource
        ) != nil {
            return
        }
        _ = createMainWindow(
            initialWorkspaceTitle: request.fileURL.lastPathComponent,
            initialWorkingDirectory: request.workingDirectory,
            initialTerminalInput: request.initialInput
        )
    }

    @discardableResult
    func pasteTextInPreferredMainWindowFromExternalLink(
        _ text: String,
        preferredWindow: NSWindow? = nil,
        shouldBringToFront: Bool = true,
        debugSource: String = "externalLink",
        onSendFailure: (() -> Void)? = nil
    ) -> Bool {
        let context: MainWindowContext? = {
            if let existing = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow) {
                return existing
            }
            let windowId = createMainWindow(initialTerminalInput: "", shouldActivate: shouldBringToFront)
            return mainWindowContexts.values.first { $0.windowId == windowId }
        }()
        guard let context else { return false }

        let window = context.window ?? windowForMainWindowId(context.windowId)
        if shouldBringToFront, let window {
            bringToFront(window)
            setActiveMainWindow(window)
        }

        guard let workspace = context.tabManager.selectedWorkspace
            ?? context.tabManager.addWorkspaceIfActive(select: shouldBringToFront, autoWelcomeIfNeeded: false) else {
            return false
        }
        // In a remote tmux mirror workspace, paste targets the existing focused
        // pane. Do NOT fall back to creating a new surface there: that would
        // route to a remote `new-window` (a surprising side effect) yet still
        // have no local pane to deliver the text to.
        let terminalPanel = workspace.focusedTerminalInputTarget()?.panel
            ?? (workspace.isRemoteTmuxMirror ? nil : workspace.newTerminalSurfaceInFocusedPane(focus: shouldBringToFront))
        guard let terminalPanel else { return false }

#if DEBUG
        cmuxDebugLog("textURL.paste source=\(debugSource) workspace=\(workspace.id.uuidString.prefix(8)) surface=\(terminalPanel.id.uuidString.prefix(8)) chars=\(text.count)")
#endif
        if shouldBringToFront {
            workspace.focusPanel(terminalPanel.id)
        }
        sendTextWhenReady(
            text,
            to: workspace,
            preferredPanelId: terminalPanel.id,
            onFailure: onSendFailure
        )
        return true
    }

    @discardableResult
    func openFilePreviewInPreferredMainWindow(
        filePath: String,
        preferredWindow: NSWindow? = nil,
        debugSource: String = "unspecified"
    ) -> Bool {
        let parentDirectory = URL(fileURLWithPath: filePath).deletingLastPathComponent().path
        let context: MainWindowContext? = {
            if let existing = preferredRegisteredMainWindowContext(preferredWindow: preferredWindow) {
                return existing
            }
            let windowId = createMainWindow(initialWorkingDirectory: parentDirectory)
            return mainWindowContexts.values.first { $0.windowId == windowId }
        }()
        guard let context else { return false }

        let window = context.window ?? windowForMainWindowId(context.windowId)
        if let window {
            bringToFront(window)
            setActiveMainWindow(window)
        }

        guard let workspace = context.tabManager.selectedWorkspace
            ?? context.tabManager.addWorkspaceIfActive(workingDirectory: parentDirectory, select: true) else {
            return false
        }
        guard let paneId = workspace.bonsplitController.focusedPaneId
            ?? workspace.bonsplitController.allPaneIds.first else {
            return false
        }

#if DEBUG
        cmuxDebugLog("file.externalOpen source=\(debugSource) path=\(filePath)")
#endif
        return !workspace.openFileSurfaces(
            inPane: paneId,
            filePaths: [filePath],
            focus: true,
            reuseExisting: true
        ).isEmpty
    }

    @discardableResult
    func addWorkspaceInPreferredMainWindow(
        title: String? = nil, titleSource: Workspace.CustomTitleSource = .user,
        workingDirectory: String? = nil,
        initialTerminalInput: String? = nil,
        initialSurface: NewWorkspaceInitialSurface = .terminal,
        initialBrowserURL: URL? = nil,
        initialBrowserOmnibarVisible: Bool = true,
        initialBrowserTransparentBackground: Bool = false,
        placementOverride: WorkspacePlacement? = nil,
        applyCreationTitleAsCustomTitle: Bool = true,
        inheritWorkingDirectory: Bool = true,
        select: Bool = true,
        shouldBringToFront: Bool = false,
        event: NSEvent? = nil,
        debugSource: String = "unspecified"
    ) -> Workspace? {
        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "request",
            source: debugSource,
            reason: "add_workspace",
            event: event,
            chosenContext: nil,
            workingDirectory: workingDirectory
        )
        #endif
        guard let context = preferredMainWindowContextForWorkspaceCreation(event: event, debugSource: debugSource) else {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "no_context",
                source: debugSource,
                reason: "context_selection_failed",
                event: event,
                chosenContext: nil,
                workingDirectory: workingDirectory
            )
            #endif
            return nil
        }
        guard let window = resolvedWindow(for: context) else {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "no_context",
                source: debugSource,
                reason: "context_window_missing",
                event: event,
                chosenContext: context,
                workingDirectory: workingDirectory
            )
            #endif
            discardOrphanedMainWindowContext(context)
            return nil
        }
        // `select: false` (a socket open without focus) creates the workspace behind
        // the current selection: no window switch, no workspace switch.
        if select {
            setActiveMainWindow(window)
        }
        if shouldBringToFront {
            bringToFront(window)
        }

        let workspace: Workspace?
        if initialSurface == .browser {
            workspace = context.tabManager.addWorkspaceIfActive(
                title: title, titleSource: titleSource,
                initialSurface: .browser,
                initialBrowserURL: initialBrowserURL,
                initialBrowserOmnibarVisible: initialBrowserOmnibarVisible,
                initialBrowserTransparentBackground: initialBrowserTransparentBackground,
                inheritWorkingDirectory: inheritWorkingDirectory,
                select: select,
                placementOverride: placementOverride,
                applyCreationTitleAsCustomTitle: applyCreationTitleAsCustomTitle
            )
        } else if workingDirectory != nil || initialTerminalInput != nil {
            workspace = context.tabManager.addWorkspaceIfActive(
                title: title, titleSource: titleSource,
                workingDirectory: workingDirectory,
                initialTerminalInput: initialTerminalInput,
                inheritWorkingDirectory: inheritWorkingDirectory,
                select: select,
                placementOverride: placementOverride,
                autoWelcomeIfNeeded: initialTerminalInput == nil,
                applyCreationTitleAsCustomTitle: applyCreationTitleAsCustomTitle
            )
        } else if title != nil {
            workspace = context.tabManager.addWorkspaceIfActive(
                title: title, titleSource: titleSource,
                inheritWorkingDirectory: inheritWorkingDirectory,
                select: select,
                placementOverride: placementOverride,
                applyCreationTitleAsCustomTitle: applyCreationTitleAsCustomTitle
            )
        } else {
            workspace = context.tabManager.addWorkspaceIfActive(
                inheritWorkingDirectory: inheritWorkingDirectory,
                select: select,
                placementOverride: placementOverride
            )
        }
        guard let workspace else { return nil }
        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "created",
            source: debugSource,
            reason: "workspace_created",
            event: event,
            chosenContext: context,
            workspaceId: workspace.id,
            workingDirectory: workingDirectory
        )
        #endif
        return workspace
    }

    func preferredMainWindowContextForWorkspaceCreation(
        event: NSEvent? = nil,
        debugSource: String = "unspecified"
    ) -> MainWindowContext? {
        let eventContext = event.flatMap {
            mainWindowContext(forShortcutEvent: $0, debugSource: "workspace.creation.prune")
        }
        // An addressable duplicate window can fail closed during reindexing;
        // retain the validated active owner until routing resolves rather than
        // pruning it merely because its cached AppKit identity is transiently
        // absent. That race only exists when the event names a window, so gate
        // the deferral on the event's addressability: an event that carries no
        // window at all (windowNumber 0 responder-chain shortcuts) has no
        // reindexing candidate to protect, and must still prune as before.
        let eventDefersActiveContextPrune = event.map { event in
            eventContext == nil && shortcutEventHasAddressableWindow(event)
        } ?? false
        if !eventDefersActiveContextPrune && pruneWindowlessActiveMainWindowContext() {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "active_context_window_missing",
                event: event,
                chosenContext: nil
            )
#endif
        }

        if let context = mainWindowContext(forShortcutEvent: event, debugSource: debugSource) {
            return context
        }

        // If a keyboard event identifies a specific window but that context
        // can't be resolved, do not fall back to another window.
        if shortcutEventHasAddressableWindow(event) {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_context_required_no_fallback",
                event: event,
                chosenContext: nil
            )
#endif
            return nil
        }

        if let keyWindow = shortcutRoutingKeyWindow,
           let context = contextForMainTerminalWindow(keyWindow) {
#if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "key_window",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        if let mainWindow = NSApp.mainWindow,
           let context = contextForMainTerminalWindow(mainWindow) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "main_window",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        for window in NSApp.orderedWindows where isMainTerminalWindow(window) {
            if let context = contextForMainTerminalWindow(window) {
                #if DEBUG
                logWorkspaceCreationRouting(
                    phase: "choose",
                    source: debugSource,
                    reason: "ordered_windows",
                    event: event,
                    chosenContext: context
                )
                #endif
                return context
            }
        }

        pruneWindowlessMainWindowContexts()
        let fallback = mainWindowContexts.values.first(where: { resolvedWindow(for: $0) != nil })
        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "choose",
            source: debugSource,
            reason: "fallback_first_context",
            event: event,
            chosenContext: fallback
        )
#endif
        return fallback
    }

    private func shortcutEventHasAddressableWindow(_ event: NSEvent?) -> Bool {
        guard let event else { return false }
        // NSEvent.windowNumber can be 0 for responder-chain events that are not
        // actually bound to an NSWindow (notably some WebKit key paths).
        return event.window != nil || event.windowNumber > 0
    }

    func mainWindowContext(
        forShortcutEvent event: NSEvent?,
        debugSource: String = "unspecified"
    ) -> MainWindowContext? {
        guard let event else { return nil }

        if let eventWindow = event.window,
           let context = contextForMainTerminalWindow(eventWindow) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_window",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

#if DEBUG
        if event.windowNumber > 0,
           let window = debugShortcutRoutingFocusedWindowOverrideForTesting.window,
           window.windowNumber == event.windowNumber,
           let context = contextForMainTerminalWindow(window) {
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "debug_focused_window_number",
                event: event,
                chosenContext: context
            )
            return context
        }
#endif

        if event.windowNumber > 0,
           let numberedWindow = NSApp.window(withWindowNumber: event.windowNumber),
           let context = contextForMainTerminalWindow(numberedWindow) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_window_number",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        if event.windowNumber > 0,
           let context = mainWindowContexts.values.first(where: { candidate in
               let window = candidate.window ?? windowForMainWindowId(candidate.windowId)
               return window?.windowNumber == event.windowNumber
           }) {
            #if DEBUG
            logWorkspaceCreationRouting(
                phase: "choose",
                source: debugSource,
                reason: "event_window_number_scan",
                event: event,
                chosenContext: context
            )
            #endif
            return context
        }

        #if DEBUG
        logWorkspaceCreationRouting(
            phase: "choose",
            source: debugSource,
            reason: "event_context_not_found",
            event: event,
            chosenContext: nil
        )
        #endif
        return nil
    }

    func preferredMainWindowContextForShortcutRouting(event: NSEvent) -> MainWindowContext? {
        if let context = mainWindowContext(forShortcutEvent: event, debugSource: "shortcut.routing") {
            return context
        }

        if shortcutEventHasAddressableWindow(event) {
            if let eventWindow = resolvedShortcutEventWindow(event),
               cmuxWindowShouldOwnCloseShortcut(eventWindow) {
                // Auxiliary cmux windows do not own a terminal tab manager. Let them fall back
                // to the active main terminal window so app shortcuts like Close Tab still route.
            } else {
#if DEBUG
                logWorkspaceCreationRouting(
                    phase: "choose",
                    source: "shortcut.routing",
                    reason: "event_context_required_no_fallback",
                    event: event,
                    chosenContext: nil
                )
#endif
                return nil
            }
        }

        if let keyWindow = shortcutRoutingKeyWindow,
           let context = contextForMainTerminalWindow(keyWindow) {
            return context
        }

        if let mainWindow = NSApp.mainWindow,
           let context = contextForMainTerminalWindow(mainWindow) {
            return context
        }

        if let activeManager = tabManager,
           let context = mainWindowContexts.values.first(where: { $0.tabManager === activeManager }) {
            return context
        }

        return mainWindowContexts.values.first
    }

    @discardableResult
    private func synchronizeShortcutRoutingContext(event: NSEvent) -> Bool {
        guard let context = preferredMainWindowContextForShortcutRouting(event: event) else {
#if DEBUG
            focusLog.append(
                "shortcut.route reason=no_context_no_fallback eventWin=\(event.windowNumber) keyCode=\(event.keyCode)"
            )
#endif
            return false
        }

        let alreadyActive =
            tabManager === context.tabManager
            && sidebarState === context.sidebarState
            && sidebarSelectionState === context.sidebarSelectionState
        if alreadyActive { return true }

        // Retire a stale active route before replacing it with a different
        // context, or workspace creation can no longer find it for cleanup.
        // A same-manager key event can arrive while its owner window is being
        // reindexed (including same-ID duplicate-window notifications); keep
        // that validated active owner until the event routing decision is
        // complete instead of pruning it as an unrelated orphan.
        if context.tabManager !== tabManager {
            pruneWindowlessActiveMainWindowContext()
        }
        if let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
        } else {
            tabManager = context.tabManager
            sidebarState = context.sidebarState
            sidebarSelectionState = context.sidebarSelectionState
            fileExplorerState = context.fileExplorerState
            TerminalController.shared.setActiveTabManager(context.tabManager)
        }

#if DEBUG
        focusLog.append(
            "shortcut.route reason=sync activeTM=\(pointerString(tabManager)) chosen={\(summarizeContextForWorkspaceRouting(context))}"
        )
#endif
        return true
    }

    private func resolvedMainWindowSource(_ window: NSWindow?) -> NSWindow? {
        guard let window else { return nil }
        if isMainTerminalWindow(window) {
            return window
        }
        if let context = contextForMainWindow(window) ?? contextForMainTerminalWindow(window) {
            return resolvedWindow(for: context)
        }
        return nil
    }

    private func positionNewMainWindow(_ window: NSWindow, relativeTo sourceWindow: NSWindow) {
        let sourceFrame = sourceWindow.frame
        let sourceScreen = sourceWindow.screen
            ?? NSScreen.screens.first(where: { $0.frame.intersects(sourceFrame) })
        guard let visibleFrame = sourceScreen?.visibleFrame else {
            window.center()
            return
        }

        let cascadeOffset: CGFloat = 24
        let minimumWindowSize = NSSize(width: 460, height: CmuxMainWindow.minimumContentSize.height)
        var frame = window.frame
        frame.origin = NSPoint(
            x: sourceFrame.minX + cascadeOffset,
            y: sourceFrame.maxY - cascadeOffset - frame.height
        )
        window.setFrame(
            Self.clampFrame(
                frame,
                within: visibleFrame,
                minWidth: minimumWindowSize.width,
                minHeight: minimumWindowSize.height
            ),
            display: false
        )
    }

    @discardableResult
    func createMainWindow(
        initialWorkspaceTitle: String? = nil,
        initialWorkingDirectory: String? = nil,
        initialTerminalInput: String? = nil,
        sessionWindowSnapshot: SessionWindowSnapshot? = nil,
        preferredWindowId: UUID? = nil,
        shouldActivate: Bool = true,
        sourceWindow preferredSourceWindow: NSWindow? = nil,
        remapClosedPanelHistoryFromSessionSnapshot: Bool = true,
        excludingStableIdentitiesFromSessionSnapshot: Set<UUID> = [],
        excludingWorkspaceIdsFromSessionSnapshot: Set<UUID> = [],
        restoredSessionSnapshotHandler: (([[UUID: UUID]], TabManager) -> Void)? = nil
    ) -> UUID {
        let isRestoringSessionWindowSnapshot = sessionWindowSnapshot != nil
        if isRestoringSessionWindowSnapshot {
            SurfaceResumeRunPromptBatch.shared.beginRestorePass()
        }
        defer {
            if isRestoringSessionWindowSnapshot {
                SurfaceResumeRunPromptBatch.shared.endRestorePass()
            }
        }

        reserveInitialSocketPathIfNeeded()
        let requestedWindowId = preferredWindowId ?? sessionWindowSnapshot?.windowId
        let windowId = availableWindowIdForNewMainWindow(preferredWindowId: requestedWindowId) ?? UUID()
        let tabManager = TabManager(
            initialWorkspaceTitle: initialWorkspaceTitle,
            initialWorkingDirectory: initialWorkingDirectory,
            initialTerminalInput: initialTerminalInput,
            autoWelcomeIfNeeded: initialTerminalInput == nil,
            tabDragTransferRegistry: tabDragTransferRegistry,
            pullRequestProbeService: pullRequestProbeService,
            workspaceCustomizationStore: self.tabManager?.workspaceCustomizationStore
                ?? WorkspaceCustomizationStore(defaults: .standard),
            nativeSSHConnectionBroker: TerminalController.shared.nativeSSHConnectionBroker,
            fileContentChangeCoordinator: self.tabManager?.fileContentChangeCoordinator,
            cloudWorkspaceSelection: cloudWorkspaceCoordinator?.makeSelectionState(),
            sshClipboardWriteTrustStore: sshClipboardWriteTrustStore
        )
        tabManager.windowId = windowId
        if let sessionWindowSnapshot {
            let restoredPanelIdsByWorkspaceIndex = tabManager.restoreSessionSnapshot(
                sessionWindowSnapshot.tabManager,
                remapClosedPanelHistory: remapClosedPanelHistoryFromSessionSnapshot,
                excludingStableIdentities: excludingStableIdentitiesFromSessionSnapshot,
                excludingWorkspaceIds: excludingWorkspaceIdsFromSessionSnapshot,
                deferBrowserPanels: true,
                workspaceCreateIdempotencyCache: TerminalController.shared.workspaceCreateIdempotencyCache
            )
            if let configFrames = sessionWindowSnapshot.configFrames {
                windowConfigFrames[windowId] = SessionConfigFrameRing(entries: configFrames)
            }
            if let originalWindowId = sessionWindowSnapshot.windowId,
               originalWindowId != windowId {
                ClosedItemHistoryStore.shared.remapWorkspaceWindowIds(from: originalWindowId, to: windowId)
                ClosedItemHistoryStore.shared.flushPendingSaves()
            }
            restoredSessionSnapshotHandler?(restoredPanelIdsByWorkspaceIndex, tabManager)
        }

        let sidebarWidth = SessionPersistencePolicy.sanitizedSidebarWidth(
            sessionWindowSnapshot?.sidebar.width
        )
#if DEBUG
        let shouldStartWithHiddenSidebarForTerminalViewportUITest =
            ProcessInfo.processInfo.environment["CMUX_UI_TEST_TERMINAL_VIEWPORT_HIDE_SIDEBAR"] == "1"
#else
        let shouldStartWithHiddenSidebarForTerminalViewportUITest = false
#endif
        let sidebarState = SidebarState(
            isVisible: shouldStartWithHiddenSidebarForTerminalViewportUITest
                ? false
                : (sessionWindowSnapshot?.sidebar.isVisible ?? true),
            persistedWidth: CGFloat(sidebarWidth)
        )
        let sidebarSelectionState = SidebarSelectionState(
            selection: sessionWindowSnapshot?.sidebar.selection.sidebarSelection ?? .tabs
        )

        // Seed the per-window Bonsplit tab-bar leading inset before ContentView first
        // renders. The initial workspace is created inside TabManager.init, at which
        // point there is no source workspace or prior window inset to inherit from, so
        // applyCreationChromeInheritance returns early and leaves the Bonsplit inset
        // at 0 — which is wrong in minimal mode with the sidebar collapsed, where the
        // native traffic lights need an 80pt reserved strip on the tab bar. Without
        // this seed, the first-frame layout can mispaint in the new window until
        // ContentView.onAppear eventually runs syncTrafficLightInset (#2737).
        let initialTabBarLeadingInset: CGFloat =
            (WorkspacePresentationModeSettings.isMinimal() && !sidebarState.isVisible)
                ? MinimalModeTitlebarDebugSettings.trafficLightTabBarLeadingInset()
                : 0
        tabManager.syncWorkspaceTabBarLeadingInset(initialTabBarLeadingInset)
        let notificationStore = TerminalNotificationStore.shared

        let cmuxConfigStore = CmuxConfigStore()
        cmuxConfigStore.wireDirectoryTracking(tabManager: tabManager)
        cmuxConfigStore.loadAll()

        let fileExplorerState = FileExplorerState()
#if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_UI_TEST_BONSPLIT_SHOW_RIGHT_SIDEBAR"] == "1" {
            fileExplorerState.mode = .files
            fileExplorerState.isVisible = true
        }
#endif

        let root = ContentView(
            updateViewModel: updateViewModel,
            windowId: windowId,
            titlebarControlsLayoutModel: titlebarControlsLayoutModel,
            devicesModel: devicesRegistry.map { DevicesPanelViewModel(registry: $0, windowID: windowId) }
        )
            .environmentObject(tabManager)
            .environmentObject(notificationStore)
            .environmentObject(sidebarState)
            .environmentObject(sidebarSelectionState)
            .environmentObject(fileExplorerState)
            .environmentObject(cmuxConfigStore)
            .environment(\.sessionDragRegistry, sessionDragRegistry)
            .environment(\.tabDragTransferRegistry, tabDragTransferRegistry)
            // AppKit hosts this ContentView in its own NSHostingView, which does
            // not inherit the App scene's SwiftUI environment. Inject the
            // settings runtime so `@LiveSetting` can resolve the stores it
            // observes throughout the main window (e.g. the sidebar). The key is
            // optional, so a nil runtime just leaves reads at their seeded
            // catalog default.
            .environment(\.settingsRuntime, settingsRuntime)
            .environment(browserDataImportCoordinator)
            .cmuxFontMagnificationEnvironment()

        // Use the current key window's size for new windows so Cmd+Shift+N
        // creates a window matching the previous one's dimensions.
        let styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let sourceContext = preferredMainWindowContextForWorkspaceCreation(
            debugSource: "createMainWindow.initialGeometry"
        )
        let sourceWindow = resolvedMainWindowSource(preferredSourceWindow)
            ?? sourceContext.flatMap { resolvedWindow(for: $0) }
        let existingFrame = sourceWindow?.frame
        let shouldTemporarilyDisallowFullScreenTiling =
            MainWindowController.shouldTemporarilyDisallowFullscreenTiling(
                sourceWindow: sourceWindow,
                restoringSessionWindow: sessionWindowSnapshot != nil
            )
        let restoredFrame = resolvedWindowFrame(from: sessionWindowSnapshot)
        let persistedGeometryFrame = (restoredFrame == nil && sourceWindow == nil)
            ? resolvedPersistedWindowGeometryFrame()
            : nil
        let initialRect: NSRect
        if restoredFrame == nil, let existingFrame {
            // Convert frame rect to content rect so the new window matches the
            // source window's actual size (frame includes titlebar insets).
            initialRect = NSWindow.contentRect(forFrameRect: existingFrame, styleMask: styleMask)
        } else if let explicitInitialFrame = restoredFrame ?? persistedGeometryFrame {
            initialRect = NSWindow.contentRect(forFrameRect: explicitInitialFrame, styleMask: styleMask)
        } else {
            initialRect = CmuxMainWindow.defaultContentRect(styleMask: styleMask)
        }

        let window = CmuxMainWindow(
            contentRect: initialRect,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        let minimumWindowSize = CmuxMainWindow.minimumContentSize
        window.minSize = minimumWindowSize
        window.contentMinSize = minimumWindowSize
        window.animationBehavior = .none
        window.title = ""
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // cmux persists and restores main windows itself. Disable AppKit window
        // restoration so the OS cannot resurrect stale duplicate main windows.
        window.isRestorable = false
        configureCmuxMainWindowDragBehavior(window)
        let explicitInitialFrame = restoredFrame ?? persistedGeometryFrame
        if let explicitInitialFrame {
            window.setFrame(explicitInitialFrame, display: false)
        } else if let sourceWindow {
            positionNewMainWindow(window, relativeTo: sourceWindow)
        } else {
            window.center()
            // Cascade using the same algorithm as upstream Ghostty: seed from
            // the window's own top-left on the first call, then advance the
            // cascade point for each subsequent window.
            if mainWindowContexts.count >= 1 {
                lastCascadePoint = window.cascadeTopLeft(from: lastCascadePoint)
            } else {
                lastCascadePoint = window.cascadeTopLeft(from: NSPoint(x: window.frame.minX, y: window.frame.maxY))
            }
        }
        // cmux owns pane focus/selection; AppKit's automatic key-view walk is
        // recursively traversed while a restored Bonsplit topology is mounted.
        // Suppress that walk only for the restore transaction; ordinary windows
        // retain AppKit's default key-view behavior.
        if isRestoringSessionWindowSnapshot {
            window.autorecalculatesKeyViewLoop = false
        }
        window.contentView = MainWindowHostingView(rootView: root)

        // Apply shared window styling.
        attachUpdateAccessory(to: window)
        applyWindowDecorations(to: window)

        // Keep a strong reference so the window isn't deallocated.
        let controller = MainWindowController(window: window)
        controller.onFrameRestorationCheckpoint = { [weak self] restoredWindow in self?.fitRestoredMainWindowFramesIfNeeded(windows: [restoredWindow]) }
        controller.onGeometryChanged = { [weak self] changedWindow in self?.handleMainWindowGeometryChange(changedWindow) }
        controller.shouldRetireZoomIntentForProgrammaticResize = { [weak self] _ in
            guard let self else { return false }
            // Capture suppression remains armed until a later persistence write.
            // Once both signatures have reconciled, ordinary active-app placement
            // owns the frame again even while that persistence firewall is armed.
            let displayReconcilePending =
                self.isScreenChangeCaptureSuppressed
                && (
                    self.screenChangeCaptureSuppressionSignature == nil
                    || self.didObserveUnknownVisibleFrameFitTopology
                )
            return NSApp.isActive
                && !self.isTerminatingApp
                && !self.isApplyingSessionRestore
                && !displayReconcilePending
        }
        if shouldTemporarilyDisallowFullScreenTiling {
            controller.disallowFullscreenTilingUntilPresentation()
        }
        controller.onClose = { [weak self, weak controller] closingWindow in
            guard let self, let controller else { return }
            guard let exactOwner = self.mainWindowOwnerIdentity(forExactWindow: closingWindow),
                  exactOwner.windowId == windowId else {
                // A rejected duplicate can share the stable identifier with the
                // surviving owner. It has no exact route, so it must not clean up
                // the surviving manager's remote sessions.
                self.mainWindowControllers.removeAll(where: { $0 === controller })
                return
            }
            let manager = exactOwner.tabManager
            // An explicit close of the window's LAST remote workspace (a tab/session
            // close) kills its remote session(s) — synced with tmux — even though it
            // also closes the app window. A plain window/quit close leaves the marker
            // unset and falls through to detach below (server stays alive for resume).
            if self.remoteTmuxController.consumeKillSessionsOnWindowClose(
                windowId: exactOwner.windowId
            ) {
                for workspace in manager.tabs where workspace.isRemoteTmuxMirror {
                    self.remoteTmuxController.handleWorkspaceClosed(workspaceId: workspace.id)
                }
            }
            self.remoteTmuxController.handleWindowWorkspacesClosed(
                workspaceIds: manager.tabs.map { $0.id }
            )
            self.mainWindowControllers.removeAll(where: { $0 === controller })
        }
        controller.shouldClose = { [weak self] candidateWindow in
            self?.handleMainTerminalWindowCloseRequest(
                candidateWindow,
                windowId: windowId,
                onCancel: nil
            ) ?? true
        }
        window.delegate = controller
        mainWindowControllers.append(controller)

        registerMainWindow(
            window,
            windowId: windowId,
            tabManager: tabManager,
            sidebarState: sidebarState,
            sidebarSelectionState: sidebarSelectionState,
            fileExplorerState: fileExplorerState,
            cmuxConfigStore: cmuxConfigStore
        )
        refreshCmuxConfigDiagnostics()
        restoreWindowDockSessionSnapshot(
            forWindowId: windowId,
            from: sessionWindowSnapshot,
            excludingStableIdentities: excludingStableIdentitiesFromSessionSnapshot,
            deferBrowserPanels: isRestoringSessionWindowSnapshot
        )
        if isRestoringSessionWindowSnapshot {
            window.autorecalculatesKeyViewLoop = true
            window.recalculateKeyViewLoop()
        }
        // The initial workspace predates its NSWindow attachment. Set the
        // native title before discovery so window-manager rules see its name.
        tabManager.refreshWindowTitle()
        publishCmuxWindowLifecycle(name: "window.created", windowId: windowId, origin: "create")
        installFileDropOverlay(on: window, tabManager: tabManager)
        if !shouldActivate || TerminalController.shouldSuppressSocketCommandActivation() {
            window.orderFront(nil)
            if shouldActivate, TerminalController.socketCommandAllowsInAppFocusMutations() {
                setActiveMainWindow(window)
            }
        } else {
            mainWindowVisibilityController.focus(
                window,
                reason: .createMainWindow,
                activation: .runningApplication([.activateAllWindows]),
                respectActivationSuppression: false
            )
        }
        if let explicitInitialFrame {
            window.setFrame(explicitInitialFrame, display: true)
#if DEBUG
            cmuxDebugLog(
                "mainWindow.initialFrameApplied source=\(restoredFrame == nil ? "persistedGeometry" : "sessionSnapshot") window=\(windowId.uuidString.prefix(8)) " +
                    "applied={\(nsRectLogDescription(window.frame))}"
            )
#endif
        }
#if DEBUG
        // Honor the shared dev-only default display (set via `cmux window
        // default-display` or the Debug menu) so every dev build, any tag and
        // any launch path, opens on the chosen monitor. Focus-safe and a no-op
        // when unset. See DevWindowDisplayDefault.
        DevWindowDisplayDefault.applyToNewWindow(window)
#endif
        return windowId
    }

    @objc func checkForUpdates(_ sender: Any?) {
        guard managedAutoUpdateAllowsCheck() else { return }
        updateController.model.setOverrideState(nil)
        updateController.checkForUpdates()
    }

    func checkForUpdatesInCustomUI() {
        guard managedAutoUpdateAllowsCheck() else { return }
        updateController.model.setOverrideState(nil)
        updateController.checkForUpdatesInCustomUI()
    }

    /// Settings > App's Try cmux NEXT (``UpdateController/tryCmuxNext()``).
    var canTryCmuxNext: Bool { updateController.canTryCmuxNext }

    func tryCmuxNext() {
        guard managedAutoUpdateAllowsCheck() else { return }
        updateController.model.setOverrideState(nil)
        updateController.tryCmuxNext()
    }

    func openWelcomeWorkspace() {
        guard let context = preferredMainWindowContextForWorkspaceCreation(event: nil, debugSource: "welcome") else {
            return
        }
        if let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
            bringToFront(window)
        }
        let launch = WelcomeBannerDelivery.prepareLaunch(context.tabManager.welcomeBannerDeliveryResolver())
        guard let workspace = context.tabManager.addWorkspaceIfActive(
            initialTerminalEnvironment: launch.environment,
            select: true,
            autoWelcomeIfNeeded: false
        ) else {
            return
        }
        if launch.delivery == .typedCommand {
            sendWelcomeCommandWhenReady(to: workspace)
        }
    }

    func sendWelcomeCommandWhenReady(to workspace: Workspace, markShownOnSend: Bool = false) {
        sendTextWhenReady(WelcomeBannerDelivery.typedCommandText, to: workspace, beforeSend: {
            if markShownOnSend {
                UserDefaults.standard.set(true, forKey: AccountCatalogSection().welcomeShown.userDefaultsKey)
            }
        })
    }

    @objc func applyUpdateIfAvailable(_ sender: Any?) {
        updateController.model.setOverrideState(nil)
        updateController.attemptUpdate() // re-resolve to the latest version at install time (#6366)
    }

    @objc func attemptUpdate(_ sender: Any?) {
        updateController.model.setOverrideState(nil)
        updateController.attemptUpdate()
    }

    func isCmuxCLIInstalledInPATH() -> Bool {
        CmuxCLIPathInstaller().isInstalled()
    }

    @objc func installCmuxCLIInPath(_ sender: Any?) {
        let installer = CmuxCLIPathInstaller()
        do {
            let outcome = try installer.install()
            var informativeText = String(localized: "cli.install.symlinkCreated", defaultValue: "Created symlink:\n\n\(outcome.destinationURL.path) -> \(outcome.sourceURL.path)")
            if outcome.usedAdministratorPrivileges {
                informativeText += "\n\n" + String(localized: "cli.install.adminRequired", defaultValue: "Administrator privileges were required to write to /usr/local/bin.")
            }
            presentCLIPathAlert(
                title: String(localized: "cli.installed", defaultValue: "cmux CLI Installed"),
                informativeText: informativeText,
                style: .informational
            )
        } catch {
            presentCLIPathAlert(
                title: String(localized: "cli.installFailed", defaultValue: "Couldn't Install cmux CLI"),
                informativeText: error.localizedDescription,
                style: .warning
            )
        }
    }

    @objc func uninstallCmuxCLIInPath(_ sender: Any?) {
        let installer = CmuxCLIPathInstaller()
        do {
            let outcome = try installer.uninstall()
            let prefix = outcome.removedExistingEntry
                ? String(localized: "cli.uninstall.removed", defaultValue: "Removed \(outcome.destinationURL.path).")
                : String(localized: "cli.uninstall.notFound", defaultValue: "No cmux CLI symlink was found at \(outcome.destinationURL.path).")
            var informativeText = prefix
            if outcome.usedAdministratorPrivileges {
                informativeText += "\n\n" + String(localized: "cli.uninstall.adminRequired", defaultValue: "Administrator privileges were required to modify /usr/local/bin.")
            }
            presentCLIPathAlert(
                title: String(localized: "cli.uninstalled", defaultValue: "cmux CLI Uninstalled"),
                informativeText: informativeText,
                style: .informational
            )
        } catch {
            presentCLIPathAlert(
                title: String(localized: "cli.uninstallFailed", defaultValue: "Couldn't Uninstall cmux CLI"),
                informativeText: error.localizedDescription,
                style: .warning
            )
        }
    }

    private func presentCLIPathAlert(
        title: String,
        informativeText: String,
        style: NSAlert.Style
    ) {
        let alert = NSAlert()
        alert.alertStyle = style
        alert.messageText = title
        alert.informativeText = informativeText
        alert.addButton(withTitle: String(localized: "common.ok", defaultValue: "OK"))

        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            alert.beginSheetModal(for: window, completionHandler: nil)
        } else {
            _ = alert.runModal()
        }
    }

    @objc func restartSocketListener(_ sender: Any?) {
        guard tabManager != nil else {
            NSSound.beep()
            return
        }

        guard socketListenerConfigurationIfEnabled() != nil else {
            TerminalController.shared.stop(cleanupDiscoveryState: true)
            NSSound.beep()
            return
        }
        restartSocketListenerIfEnabled(source: "menu.command")
    }

    /// All open workspaces across every window, for the Sleepy Mode pet census
    /// (counts the coding agents the user currently has running).
    func openWorkspacesForPetCensus() -> [Workspace] {
        mainWindowContexts.values.flatMap { $0.tabManager.tabs }
    }

    private func setupMenuBarExtra() {
        guard menuBarExtraController == nil else { return }
        removeTransientGlobalSearchMenuBarExtraController()
        menuBarExtraController = makeMenuBarExtraController()
        SleepyModeController.shared.onStateChange = { [weak self] in
            self?.menuBarExtraController?.refreshForDebugControls()
        }
    }

    private func makeMenuBarExtraController() -> MenuBarExtraController {
        let store = TerminalNotificationStore.shared
        return MenuBarExtraController(
            notificationStore: store,
            caffeineController: caffeineController,
            onShowGlobalSearch: { button, onDismiss in
                GlobalSearchCoordinator.shared.togglePalette(anchor: button, onDismiss: onDismiss)
            },
            onShowMainWindow: { [weak self] in
                self?.showMainWindowFromMenuBar()
            },
            onShowNotifications: { [weak self] in
                self?.showNotificationsPopoverFromMenuBar()
            },
            onOpenNotification: { [weak self] notification in
                _ = self?.openTerminalNotification(notification)
            },
            onJumpToLatestUnread: { [weak self] in
                self?.jumpToLatestUnread()
            },
            onOpenTaskManager: {
                TaskManagerWindowController.shared.show()
            },
            onToggleSleepyMode: {
                SleepyModeController.shared.toggle()
            },
            onCheckForUpdates: { [weak self] in
                self?.checkForUpdates(nil)
            },
            onOpenPreferences: { [weak self] in
                self?.openPreferencesWindow(debugSource: "menuBarExtra")
            },
            onQuitApp: {
                AppDelegate.requestApplicationTermination()
            },
            cloudMenuEntries: { [weak self] in
                guard let self else { return [] }
                return CloudMenuContent.entries(
                    self.cloudMenuContext(),
                    actions: self.cloudMenuActions(fromStatusItem: true),
                    layout: .statusItem
                )
            },
            onCloudMenuWillOpen: {
                CloudMenuModel.shared.menuWillOpen()
            }
        )
    }

    func toggleGlobalSearchPalette() {
        if menuBarExtraController == nil,
           MenuBarExtraSettings.shouldInstallMenuBarExtra() {
            setupMenuBarExtra()
        }

        if let menuBarExtraController,
           menuBarExtraController.toggleGlobalSearchPalette() {
            return
        }

        if toggleGlobalSearchPaletteFromTransientMenuBarExtra() {
            return
        }

        NSSound.beep()
    }

    private func toggleGlobalSearchPaletteFromTransientMenuBarExtra() -> Bool {
        if let controller = transientGlobalSearchMenuBarExtraController {
            if controller.toggleGlobalSearchPalette(
                onDismiss: transientGlobalSearchDismissalHandler(for: controller)
            ) {
                return true
            }
            controller.removeFromMenuBar()
            transientGlobalSearchMenuBarExtraController = nil
        }

        let controller = makeMenuBarExtraController()
        transientGlobalSearchMenuBarExtraController = controller

        let onDismiss = transientGlobalSearchDismissalHandler(for: controller)

        guard controller.toggleGlobalSearchPalette(onDismiss: onDismiss) else {
            controller.removeFromMenuBar()
            transientGlobalSearchMenuBarExtraController = nil
            return false
        }

        return true
    }

    private func removeTransientGlobalSearchMenuBarExtraController() {
        transientGlobalSearchMenuBarExtraController?.removeFromMenuBar()
        transientGlobalSearchMenuBarExtraController = nil
    }

    private func transientGlobalSearchDismissalHandler(
        for controller: MenuBarExtraController
    ) -> () -> Void {
        return { [weak self, weak controller] in
            guard let self,
                  let controller,
                  self.transientGlobalSearchMenuBarExtraController === controller else {
                return
            }
            controller.removeFromMenuBar()
            self.transientGlobalSearchMenuBarExtraController = nil
        }
    }

    private func installMenuBarVisibilityObserver() {
        guard menuBarVisibilityObserver == nil else { return }
        menuBarVisibilityObserver = NotificationCenter.default.addUserDefaultsObserver(object: nil) { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncApplicationPresentationPreferences()
            }
        }
    }

    private func syncApplicationPresentationPreferences(defaults: UserDefaults = .standard) {
        MenuBarOnlySettings.normalizeLegacyStoredPreference(defaults: defaults)
        syncActivationPolicy(defaults: defaults)
        syncMenuBarExtraVisibility(defaults: defaults)
        computerUseUXCoordinator.install {
            [weak self] workspaceID, surfaceID, effectIsCurrent in
            _ = self?.focusTerminal(
                tabId: workspaceID,
                surfaceId: surfaceID,
                while: effectIsCurrent
            )
        }
    }

    private func installMobileHostSettingsObserver() {
        guard mobileHostSettingsObserver == nil else { return }
        mobileHostSettingsObserver = NotificationCenter.default.addUserDefaultsObserver(object: nil) { [weak self] in
            Task { @MainActor [weak self] in
                self?.syncMobileHostService()
            }
        }
    }

    private func syncMobileHostService() {
        MobileHostService.shared.syncToSettings()
    }

    private func syncActivationPolicy(defaults: UserDefaults = .standard) {
        MenuBarOnlySettings.applyActivationPolicy(defaults: defaults)
    }

    private func syncMenuBarExtraVisibility(defaults: UserDefaults = .standard) {
        let shouldInstall = MenuBarExtraSettings.shouldInstallMenuBarExtra(defaults: defaults)
        let previousShouldInstall = lastMenuBarExtraShouldInstall
        lastMenuBarExtraShouldInstall = shouldInstall

        if shouldInstall {
            setupMenuBarExtra()
            return
        }

        let hadPersistentController = menuBarExtraController != nil
        menuBarExtraController?.removeFromMenuBar()
        menuBarExtraController = nil
        if previousShouldInstall == true || hadPersistentController {
            removeTransientGlobalSearchMenuBarExtraController()
        }
    }

    // presentPreferencesWindow / openPreferencesWindow live in
    // Sources/App/AppDelegateSettingsPresentation.swift.

    func refreshMenuBarExtraForDebug() {
        menuBarExtraController?.refreshForDebugControls()
    }

    func openTaskManagerWindow() {
        TaskManagerWindowController.shared.show()
    }

    func captureMainWindowVisibilityRestoreTargetsForApplicationHide() {
        var windows = mainWindowsForVisibilityController()
        // A window can be in the recoverable ledger while its context is being
        // replaced. Keep that exact window in the application-hide capture so
        // an orderOut transition still participates in restore topology.
        for route in mainWindowLifecycleCoordinator.orphanedRoutes() {
            guard let window = route.window,
                  !windows.contains(where: { $0 === window }) else { continue }
            windows.append(window)
        }
        mainWindowVisibilityController.captureHiddenWindowRestoreTargets(windows: windows)
    }

    func mainWindowParticipatesInRestoreTopology(_ window: NSWindow) -> Bool {
        mainWindowVisibilityController.participatesInRestoreTopology(window)
    }

    func dismissMainWindowFromWindowChrome(_ window: NSWindow) {
        mainWindowVisibilityController.dismissWindows(windows: [window], reason: .titlebarDismiss)
    }

    func toggleApplicationVisibilityFromGlobalHotkey() {
        mainWindowVisibilityController.toggleApplicationVisibility(
            windows: mainWindowsForVisibilityController(),
            reason: .globalHotkey
        )
    }

    @discardableResult
    func activateMainWindowFromSocket() -> Bool {
        let window = preferredMainWindowForVisibilityActivation() ?? {
            let windowId = ensureInitialMainWindowIfNeeded(shouldActivate: false)
            return windowForMainWindowId(windowId)
        }()
        guard let window else { return false }
        return mainWindowVisibilityController.focus(
            window,
            reason: .socketActivate,
            activation: .runningApplication([.activateAllWindows]),
            respectActivationSuppression: false
        )
    }

    @discardableResult
    func focusWindowForAppActivation(
        _ window: NSWindow,
        reason: MainWindowVisibilityController.Reason
    ) -> Bool {
        mainWindowVisibilityController.focus(
            window,
            reason: reason,
            activation: .runningApplication([.activateAllWindows]),
            respectActivationSuppression: false
        )
    }

    private func preferredMainWindowForVisibilityActivation() -> NSWindow? {
        if let keyWindow = NSApp.keyWindow,
           isMainTerminalWindow(keyWindow) {
            return keyWindow
        }
        if let mainWindow = NSApp.mainWindow,
           isMainTerminalWindow(mainWindow) {
            return mainWindow
        }
        if let visibleContext = sortedMainWindowContextsForSessionSnapshot().first(where: { context in
            guard let window = resolvedWindow(for: context) else { return false }
            return window.isVisible && !window.isMiniaturized
        }) {
            return resolvedWindow(for: visibleContext)
        }
        return sortedMainWindowContextsForSessionSnapshot()
            .compactMap { resolvedWindow(for: $0) }
            .first
    }

    @MainActor
    func preferredMainWindowForSettingsPresentation() -> NSWindow? {
        preferredMainWindowForVisibilityActivation()
    }

    @discardableResult func showMainWindowFromMenuBar() -> NSWindow? {
        if let window = mainWindowVisibilityController.showApplicationWindows(
            windows: mainWindowsForVisibilityController(),
            reason: .menuBar
        ) {
            return window
        }

        let windowId = ensureInitialMainWindowIfNeeded(shouldActivate: false)
        guard let window = windowForMainWindowId(windowId) else {
            NSSound.beep()
            return nil
        }
        _ = mainWindowVisibilityController.focus(
            window,
            reason: .menuBar,
            respectActivationSuppression: false
        )
        return window
    }

    func mainWindowsForVisibilityController() -> [NSWindow] {
        var windows: [NSWindow] = []
        for context in sortedMainWindowContextsForSessionSnapshot() {
            guard let window = resolvedWindow(for: context) else { continue }
            if !windows.contains(where: { $0 === window }) {
                windows.append(window)
            }
        }
        // AppKit's SwiftUI WindowGroup briefly exposes an unregistered
        // bootstrap window with the bare `cmux.main` identifier. It is
        // intentionally absent from this context-owned list so UI-test
        // recovery can create the real terminal window.
        return windows
    }

    func showNotificationsPopoverFromMenuBar() {
        let context: MainWindowContext? = {
            if let keyWindow = NSApp.keyWindow,
               let keyContext = contextForMainTerminalWindow(keyWindow) {
                return keyContext
            }
            if let first = mainWindowContexts.values.first {
                return first
            }
            let windowId = createMainWindow()
            return mainWindowContexts.values.first(where: { $0.windowId == windowId })
        }()

        if let context,
           let window = context.window ?? windowForMainWindowId(context.windowId) {
            setActiveMainWindow(window)
            bringToFront(window)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.titlebarAccessoryController.showNotificationsPopover(animated: false)
        }
    }

    #if DEBUG
    @objc func showUpdatePill(_ sender: Any?) {
        updateViewModel.debugOverrideText = nil
        updateController.model.setOverrideState(.installing(.init(isAutoUpdate: true, retryTerminatingApplication: {}, dismiss: {})))
    }

    @objc func showUpdatePillLongNightly(_ sender: Any?) {
        updateViewModel.debugOverrideText = "Update Available: 0.32.0-nightly+20260216.abc1234"
        updateController.model.setOverrideState(.notFound(.init(acknowledgement: {})))
    }

    @objc func showUpdatePillLoading(_ sender: Any?) {
        updateViewModel.debugOverrideText = nil
        updateController.model.setOverrideState(.checking(.init(cancel: {})))
    }

    @objc func hideUpdatePill(_ sender: Any?) {
        updateViewModel.debugOverrideText = nil
        updateController.model.setOverrideState(.idle)
    }

    @objc func clearUpdatePillOverride(_ sender: Any?) {
        updateViewModel.debugOverrideText = nil
        updateController.model.setOverrideState(nil)
    }
#endif

    @objc func copyUpdateLogs(_ sender: Any?) {
        let logText = updateLog.snapshot()
        let payload: String
        if logText.isEmpty {
            payload = "No update logs captured.\nLog file: \(updateLog.logPath())"
        } else {
            payload = logText + "\nLog file: \(updateLog.logPath())"
        }
        GhosttyApp.terminalPasteboard.writeString(
            payload,
            to: .general
        )
    }
    @objc func copyFocusLogs(_ sender: Any?) {
        let logText = focusLog.snapshot()
        let payload: String
        if logText.isEmpty {
            payload = "No focus logs captured.\nLog file: \(focusLog.logPath())"
        } else {
            payload = logText + "\nLog file: \(focusLog.logPath())"
        }
        GhosttyApp.terminalPasteboard.writeString(
            payload,
            to: .general
        )
    }

    @objc private func handleFeedRequestFocus(_ notification: Notification) {
        guard let workspaceId = notification.userInfo?["workspaceId"] as? String,
              let surfaceId = notification.userInfo?["surfaceId"] as? String
        else { return }

        // Invoke the existing V2 commands so the Feed-layer focus request
        // goes through the same code path as a socket-initiated focus.
        // Serialize through JSON so we reuse the v2 command parser.
        let controller = TerminalController.shared
        let invoke: (String, [String: Any]) -> Void = { method, params in
            let payload: [String: Any] = [
                "id": UUID().uuidString,
                "method": method,
                "params": params
            ]
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  let line = String(data: data, encoding: .utf8)
            else { return }
            _ = controller.handleSocketLine(line)
        }
        invoke("workspace.select", ["workspace_id": workspaceId])
        invoke("surface.focus", ["surface_id": surfaceId])
        // Flash the terminal's own focus ring (same visual as
        // cmd+shift+H / Flash Focused Panel) so the user's eye is
        // pulled to the terminal content the Feed jumped to.
        invoke("surface.trigger_flash", ["surface_id": surfaceId])
    }

    @objc private func handleFeedRequestSendText(_ notification: Notification) {
        guard let workspaceId = notification.userInfo?["workspaceId"] as? String,
              let surfaceId = notification.userInfo?["surfaceId"] as? String,
              let text = notification.userInfo?["text"] as? String,
              !text.isEmpty
        else { return }

        // Share the phone composer's literal paste and provider-aware submit
        // key. Appending CR to paste text inserts a newline in agent editors.
        Task { @MainActor in
            _ = await TerminalController.shared.v2MobileTerminalPaste(params: [
                "workspace_id": workspaceId,
                "surface_id": surfaceId,
                "text": text,
                "submit_key": "return",
            ])
        }
    }

    @objc private func handleAgentInboxReplyFieldFocusChanged(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        let isFocused = notification.userInfo?["focused"] as? Bool ?? false
        if isFocused {
            agentInboxReplyFieldWindow = window
        } else if agentInboxReplyFieldWindow === window {
            agentInboxReplyFieldWindow = nil
        }
    }

    @objc private func handleReactGrabDidCopySelection(_ notification: Notification) {
        let browserPanelId = notification.userInfo?[ReactGrabPastebackNotificationKey.browserPanelId] as? UUID
        guard let workspaceId = notification.userInfo?[ReactGrabPastebackNotificationKey.workspaceId] as? UUID,
              let returnPanelId = notification.userInfo?[ReactGrabPastebackNotificationKey.returnPanelId] as? UUID,
              let content = notification.userInfo?[ReactGrabPastebackNotificationKey.content] as? String else {
#if DEBUG
            cmuxDebugLog(
                "reactGrab.pasteback h3.didCopy.drop " +
                "reason=missingNotificationFields " +
                "workspace=\(Self.debugShortId(notification.userInfo?[ReactGrabPastebackNotificationKey.workspaceId] as? UUID)) " +
                "browser=\(Self.debugShortId(browserPanelId)) " +
                "return=\(Self.debugShortId(notification.userInfo?[ReactGrabPastebackNotificationKey.returnPanelId] as? UUID)) " +
                "hasContent=\((notification.userInfo?[ReactGrabPastebackNotificationKey.content] as? String) != nil ? 1 : 0)"
            )
#endif
            return
        }

        guard let manager = tabManagerFor(tabId: workspaceId),
              let workspace = manager.tabs.first(where: { $0.id == workspaceId }) else {
#if DEBUG
            cmuxDebugLog(
                "reactGrab.pasteback h3.didCopy.drop " +
                "reason=missingWorkspace workspace=\(Self.debugShortId(workspaceId)) " +
                "browser=\(Self.debugShortId(browserPanelId)) return=\(Self.debugShortId(returnPanelId))"
            )
#endif
            return
        }

        guard workspace.terminalPanel(for: returnPanelId) != nil else {
#if DEBUG
            cmuxDebugLog(
                "reactGrab.pasteback h3.didCopy.drop " +
                "reason=missingReturnTerminal workspace=\(Self.debugShortId(workspaceId)) " +
                "browser=\(Self.debugShortId(browserPanelId)) return=\(Self.debugShortId(returnPanelId)) " +
                "focused=\(Self.debugShortId(workspace.focusedPanelId))"
            )
#endif
            return
        }

#if DEBUG
        cmuxDebugLog(
            "reactGrab.pasteback h3.didCopy " +
            "workspace=\(Self.debugShortId(workspaceId)) " +
            "browser=\(Self.debugShortId(browserPanelId)) " +
            "return=\(Self.debugShortId(returnPanelId)) " +
            "focusedBefore=\(Self.debugShortId(workspace.focusedPanelId)) len=\(content.count)"
        )
#endif
        manager.focusTab(workspaceId, surfaceId: returnPanelId, suppressFlash: true)
#if DEBUG
        cmuxDebugLog(
            "reactGrab.pasteback h1.focusRequested " +
            "workspace=\(Self.debugShortId(workspaceId)) " +
            "return=\(Self.debugShortId(returnPanelId)) " +
            "focusedAfterRequest=\(Self.debugShortId(workspace.focusedPanelId))"
        )
#endif
        sendTextWhenReady(content, to: workspace, preferredPanelId: returnPanelId)
    }

    nonisolated private static func debugShortId(_ id: UUID?) -> String {
        id.map { String($0.uuidString.prefix(5)) } ?? "nil"
    }

    static func resolveTerminalPanelForTextSend(in tab: Tab, preferredPanelId: UUID? = nil) -> TerminalPanel? {
        if let preferredPanelId {
            return tab.terminalInputTarget(forPanelID: preferredPanelId)?.panel
        }
        return tab.focusedTerminalInputTarget()?.panel
    }

    private func sendTextWhenReady(
        _ text: String,
        to tab: Tab,
        preferredPanelId: UUID? = nil,
        beforeSend: (() -> Void)? = nil,
        onFailure: (() -> Void)? = nil
    ) {
        let isReactGrabPasteback = preferredPanelId != nil
#if DEBUG
        let initialTargetPanel = Self.resolveTerminalPanelForTextSend(
            in: tab,
            preferredPanelId: preferredPanelId
        )
        if isReactGrabPasteback {
            cmuxDebugLog(
                "reactGrab.pasteback h2.send.start " +
                "workspace=\(Self.debugShortId(tab.id)) " +
                "preferred=\(Self.debugShortId(preferredPanelId)) " +
                "focused=\(Self.debugShortId(tab.focusedPanelId)) " +
                "focusedTerminal=\(Self.debugShortId(tab.focusedTerminalPanel?.id)) " +
                "resolved=\(Self.debugShortId(initialTargetPanel?.id)) " +
                "surfaceReady=\(initialTargetPanel?.surface.surface != nil ? 1 : 0) len=\(text.count)"
            )
        }
#endif
        if let terminalPanel = Self.resolveTerminalPanelForTextSend(
            in: tab,
            preferredPanelId: preferredPanelId
        ),
           terminalPanel.isAgentHibernated {
            beforeSend?()
            if !terminalPanel.sendText(text) {
                onFailure?()
            }
            return
        }

        if let terminalPanel = Self.resolveTerminalPanelForTextSend(
            in: tab,
            preferredPanelId: preferredPanelId
        ),
           terminalPanel.surface.surface != nil {
#if DEBUG
            if isReactGrabPasteback {
                cmuxDebugLog(
                    "reactGrab.pasteback h2.send.immediate " +
                    "workspace=\(Self.debugShortId(tab.id)) " +
                    "target=\(Self.debugShortId(terminalPanel.id)) len=\(text.count)"
                )
            }
#endif
            beforeSend?()
            let didSend = terminalPanel.sendText(text)
#if DEBUG
            if isReactGrabPasteback, didSend {
                cmuxDebugLog(
                    "reactGrab.pasteback h2.send.sent " +
                    "workspace=\(Self.debugShortId(tab.id)) " +
                    "target=\(Self.debugShortId(terminalPanel.id)) mode=immediate len=\(text.count)"
                )
            }
#endif
            if !didSend {
                onFailure?()
            }
            return
        }

        Self.resolveTerminalPanelForTextSend(in: tab, preferredPanelId: preferredPanelId)?.surface.requestInputDemandSurfaceStartIfNeeded()
        var resolved = false
        var readyObserver: NSObjectProtocol?
        var focusObserver: NSObjectProtocol?
        var firstResponderObserver: NSObjectProtocol?
        var panelsCancellable: AnyCancellable?

        func cleanupObservers() {
            if let readyObserver {
                NotificationCenter.default.removeObserver(readyObserver)
            }
            if let focusObserver {
                NotificationCenter.default.removeObserver(focusObserver)
            }
            if let firstResponderObserver {
                NotificationCenter.default.removeObserver(firstResponderObserver)
            }
            panelsCancellable?.cancel()
        }

        func finishIfReady() {
            let terminalPanel = Self.resolveTerminalPanelForTextSend(
                in: tab,
                preferredPanelId: preferredPanelId
            )
#if DEBUG
            if isReactGrabPasteback {
                cmuxDebugLog(
                    "reactGrab.pasteback h2.finishIfReady " +
                    "workspace=\(Self.debugShortId(tab.id)) " +
                    "preferred=\(Self.debugShortId(preferredPanelId)) " +
                    "focused=\(Self.debugShortId(tab.focusedPanelId)) " +
                    "resolved=\(Self.debugShortId(terminalPanel?.id)) " +
                    "surfaceReady=\(terminalPanel?.surface.surface != nil ? 1 : 0) alreadyResolved=\(resolved ? 1 : 0)"
                )
            }
#endif
            guard !resolved,
                  let terminalPanel,
                  terminalPanel.surface.surface != nil else { return }
            resolved = true
            cleanupObservers()
            beforeSend?()
            let didSend = terminalPanel.sendText(text)
#if DEBUG
            if isReactGrabPasteback, didSend {
                cmuxDebugLog(
                    "reactGrab.pasteback h2.send.sent " +
                    "workspace=\(Self.debugShortId(tab.id)) " +
                    "target=\(Self.debugShortId(terminalPanel.id)) mode=delayed len=\(text.count)"
                )
            }
#endif
            if !didSend {
                onFailure?()
            }
        }

        panelsCancellable = tab.panelsPublisher
            .map { _ in () }
            .sink { _ in
#if DEBUG
                if isReactGrabPasteback {
                    cmuxDebugLog(
                        "reactGrab.pasteback h2.panelsChanged " +
                        "workspace=\(Self.debugShortId(tab.id)) " +
                        "focused=\(Self.debugShortId(tab.focusedPanelId))"
                    )
                }
#endif
                finishIfReady()
            }
        if isReactGrabPasteback {
            focusObserver = NotificationCenter.default.addObserver(
                forName: .ghosttyDidFocusSurface,
                object: nil,
                queue: .main
            ) { note in
                guard let candidateTabId = note.userInfo?[GhosttyNotificationKey.tabId] as? UUID,
                      candidateTabId == tab.id,
                      let candidateSurfaceId = note.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID else {
                    return
                }
#if DEBUG
                cmuxDebugLog(
                    "reactGrab.pasteback h1.focusEvent " +
                    "workspace=\(Self.debugShortId(candidateTabId)) " +
                    "surface=\(Self.debugShortId(candidateSurfaceId)) " +
                    "target=\(Self.debugShortId(preferredPanelId)) " +
                    "match=\(candidateSurfaceId == preferredPanelId ? 1 : 0)"
                )
#endif
            }
            firstResponderObserver = NotificationCenter.default.addObserver(
                forName: .ghosttyDidBecomeFirstResponderSurface,
                object: nil,
                queue: .main
            ) { note in
                guard let candidateTabId = note.userInfo?[GhosttyNotificationKey.tabId] as? UUID,
                      candidateTabId == tab.id,
                      let candidateSurfaceId = note.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID else {
                    return
                }
#if DEBUG
                cmuxDebugLog(
                    "reactGrab.pasteback h1.firstResponderEvent " +
                    "workspace=\(Self.debugShortId(candidateTabId)) " +
                    "surface=\(Self.debugShortId(candidateSurfaceId)) " +
                    "target=\(Self.debugShortId(preferredPanelId)) " +
                    "match=\(candidateSurfaceId == preferredPanelId ? 1 : 0)"
                )
#endif
            }
        }
        readyObserver = NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { note in
            guard let workspaceId = note.userInfo?["workspaceId"] as? UUID,
                  workspaceId == tab.id else { return }
            let surfaceId = note.userInfo?["surfaceId"] as? UUID
#if DEBUG
            if isReactGrabPasteback {
                cmuxDebugLog(
                    "reactGrab.pasteback h2.surfaceReadyEvent " +
                    "workspace=\(Self.debugShortId(workspaceId)) " +
                    "surface=\(Self.debugShortId(surfaceId)) " +
                    "target=\(Self.debugShortId(preferredPanelId)) " +
                    "match=\(surfaceId == preferredPanelId ? 1 : 0)"
                )
            }
#endif
            if let preferredPanelId,
               let surfaceId,
               surfaceId != preferredPanelId {
                return
            }
            finishIfReady()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            if !resolved {
                resolved = true
#if DEBUG
                if isReactGrabPasteback {
                    cmuxDebugLog(
                        "reactGrab.pasteback h2.send.timeout " +
                        "workspace=\(Self.debugShortId(tab.id)) " +
                        "preferred=\(Self.debugShortId(preferredPanelId)) " +
                        "focused=\(Self.debugShortId(tab.focusedPanelId)) " +
                        "focusedTerminal=\(Self.debugShortId(tab.focusedTerminalPanel?.id))"
                    )
                }
#endif
                cleanupObservers()
                NSLog("Command send: surface not ready after 3.0s")
                onFailure?()
            }
        }
    }

#if DEBUG
    private let debugColorWorkspaceTitlePrefix = "Debug Color - "
    private let debugPerfWorkspaceTitlePrefix = "Debug Perf - "
    private var debugStressWorkspaceCreationInProgress = false
    private var debugStressLagProbeEnabled = false
    private let debugStressWorkspaceCount = 20
    private let debugStressPaneCount = 4
    private let debugStressTabsPerPane = 4
    private let debugStressYieldInterval = 4
    private let debugStressSurfaceLoadTimeoutSeconds: TimeInterval = 10.0

    @objc func openDebugScrollbackTab(_ sender: Any?) {
        guard let tabManager else { return }
        guard let tab = tabManager.addWorkspaceIfActive() else { return }
        let config = GhosttyConfig.loadForCmux()
        let minimumTargetBytes = 2_000_000
        let maximumTargetBytes = 200_000_000
        let minimumLineCount = 2000
        let effectiveLimit = max(config.scrollbackLimit, 0)
        let doubledLimit = min(effectiveLimit, maximumTargetBytes / 2) * 2
        let targetBytes = min(max(doubledLimit, minimumTargetBytes), maximumTargetBytes)
        // `%06d` guarantees at least a 6-digit field width. Any lines beyond
        // 999,999 only get wider, so this conservative floor always emits at
        // least `targetBytes` without oscillating at digit-count boundaries.
        let baseBytesPerLine = "scrollback 000000\n".utf8.count
        let lineCount = max((targetBytes + baseBytesPerLine - 1) / baseBytesPerLine, minimumLineCount)

        let command = #"awk 'BEGIN { for (i = 1; i <= \#(lineCount); ++i) printf "scrollback %06d\n", i }'"# + "\n"
        sendTextWhenReady(command, to: tab)
    }

    @objc func openDebugLoremTab(_ sender: Any?) {
        guard let tabManager else { return }
        guard let tab = tabManager.addWorkspaceIfActive() else { return }
        let lineCount = 2000
        let base = "Lorem ipsum dolor sit amet, consectetur adipiscing elit. Sed do eiusmod tempor incididunt ut labore."
        var lines: [String] = []
        lines.reserveCapacity(lineCount)
        for index in 1...lineCount {
            lines.append(String(format: "%04d %@", index, base))
        }
        let payload = lines.joined(separator: "\n") + "\n"
        sendTextWhenReady(payload, to: tab)
    }

    @objc func openDebugAgentSessionReact(_ sender: Any?) {
        openDebugAgentSession(rendererKind: .react)
    }

    @objc func openDebugAgentSessionSolid(_ sender: Any?) {
        openDebugAgentSession(rendererKind: .solid)
    }

    private func openDebugAgentSession(rendererKind: AgentSessionRendererKind) {
        guard let manager = activeTabManagerForCommands(),
              let workspace = manager.selectedWorkspace,
              let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first else {
            return
        }
        _ = workspace.newAgentSessionSurface(
            inPane: paneId,
            providerID: .codex,
            rendererKind: rendererKind,
            workingDirectory: workspace.currentDirectory,
            focus: true
        )
    }

    @objc func openDebugColorComparisonWorkspaces(_ sender: Any?) {
        guard let tabManager else { return }

        let palette = WorkspaceTabColorSettings.palette()
        guard !palette.isEmpty else { return }

        var existingByTitle: [String: Workspace] = [:]
        for tab in tabManager.tabs {
            guard let title = tab.customTitle,
                  title.hasPrefix(debugColorWorkspaceTitlePrefix) else { continue }
            existingByTitle[title] = tab
        }

        for entry in palette {
            let title = "\(debugColorWorkspaceTitlePrefix)\(entry.name)"
            let targetTab: Workspace
            if let existing = existingByTitle[title] {
                targetTab = existing
            } else {
                guard let createdTab = tabManager.addWorkspaceIfActive() else { return }
                targetTab = createdTab
            }
            tabManager.setCustomTitle(tabId: targetTab.id, title: title)
            tabManager.setTabColor(tabId: targetTab.id, color: entry.hex)
        }
    }

    @objc func openDebugStressWorkspacesWithLoadedSurfaces(_ sender: Any?) {
        guard !debugStressWorkspaceCreationInProgress else { return }
        guard let tabManager else { return }

        debugStressLagProbeEnabled = true
        debugStressWorkspaceCreationInProgress = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.debugStressWorkspaceCreationInProgress = false }

            let totalStart = ProcessInfo.processInfo.systemUptime
            let originalSelectedWorkspaceId = tabManager.selectedTabId
            var created: [Workspace] = []
            created.reserveCapacity(self.debugStressWorkspaceCount)
            var layoutFailures = 0
            var cumulativeWorkspaceMs: Double = 0
            var slowWorkspaceCount = 0
            var worstWorkspaceMs: Double = 0

            cmuxDebugLog(
                "stress.setup.start workspaces=\(self.debugStressWorkspaceCount) panes=\(self.debugStressPaneCount) " +
                "tabsPerPane=\(self.debugStressTabsPerPane) lagProbe=1"
            )

            for index in 0..<self.debugStressWorkspaceCount {
                let workspaceStart = ProcessInfo.processInfo.systemUptime
                guard let workspace = tabManager.acquireOptionalWorkspaceIfActive({
                    tabManager.addWorkspaceIfActive(select: false, placementOverride: .end)
                }) else {
                    break
                }
                created.append(workspace)
                tabManager.setCustomTitle(
                    tabId: workspace.id,
                    title: "\(self.debugPerfWorkspaceTitlePrefix)\(index + 1)"
                )

                if !(await self.configureDebugStressWorkspaceLayout(
                    workspace,
                    paneCount: self.debugStressPaneCount,
                    tabsPerPane: self.debugStressTabsPerPane
                )) {
                    layoutFailures += 1
                }

                let workspaceMs = (ProcessInfo.processInfo.systemUptime - workspaceStart) * 1000.0
                cumulativeWorkspaceMs += workspaceMs
                worstWorkspaceMs = max(worstWorkspaceMs, workspaceMs)
                if workspaceMs >= 35 {
                    slowWorkspaceCount += 1
                }

                if workspaceMs >= 35 || ((index + 1) % 5 == 0) {
                    let pending = self.pendingDebugTerminalSurfaceCount(in: created)
                    cmuxDebugLog(
                        "stress.setup.workspace idx=\(index + 1)/\(self.debugStressWorkspaceCount) " +
                        "ms=\(String(format: "%.2f", workspaceMs)) failures=\(layoutFailures) pending=\(pending)"
                    )
                }

                if ((index + 1) % self.debugStressYieldInterval) == 0 {
                    await Task.yield()
                }
            }

            let creationElapsedMs = (ProcessInfo.processInfo.systemUptime - totalStart) * 1000.0
            let loadStats = await self.loadAllDebugStressWorkspacesForTerminalSurfaceReadiness(
                created,
                tabManager: tabManager
            )
            let totalElapsedMs = (ProcessInfo.processInfo.systemUptime - totalStart) * 1000.0
            let avgWorkspaceMs = created.isEmpty ? 0 : (cumulativeWorkspaceMs / Double(created.count))
            let expectedSurfaceCount = self.debugStressWorkspaceCount
                * self.debugStressPaneCount
                * self.debugStressTabsPerPane
            if let originalSelectedWorkspaceId,
               tabManager.tabs.contains(where: { $0.id == originalSelectedWorkspaceId }) {
                tabManager.selectedTabId = originalSelectedWorkspaceId
            }

            cmuxDebugLog(
                "stress.setup.done createMs=\(String(format: "%.2f", creationElapsedMs)) " +
                "loadMs=\(String(format: "%.2f", loadStats.elapsedMs)) loadedPanels=\(loadStats.loadedPanels) " +
                "loadFailures=\(loadStats.failedPanels) totalMs=\(String(format: "%.2f", totalElapsedMs)) " +
                "workspaceAvgMs=\(String(format: "%.2f", avgWorkspaceMs)) workspaceWorstMs=\(String(format: "%.2f", worstWorkspaceMs)) " +
                "workspaceSlowCount=\(slowWorkspaceCount) waitAttempts=\(loadStats.attempts) " +
                "pendingSurfaces=\(loadStats.pendingSurfaces) expectedSurfaces=\(expectedSurfaceCount)"
            )

            NSLog(
                "Debug stress workspaces: created=%d panesPerWorkspace=%d tabsPerPane=%d expectedSurfaces=%d layoutFailures=%d pendingSurfaces=%d createMs=%.2f loadMs=%.2f loadedPanels=%d failedPanels=%d totalMs=%.2f workspaceAvgMs=%.2f workspaceWorstMs=%.2f waitAttempts=%d",
                self.debugStressWorkspaceCount,
                self.debugStressPaneCount,
                self.debugStressTabsPerPane,
                expectedSurfaceCount,
                layoutFailures,
                loadStats.pendingSurfaces,
                creationElapsedMs,
                loadStats.elapsedMs,
                loadStats.loadedPanels,
                loadStats.failedPanels,
                totalElapsedMs,
                avgWorkspaceMs,
                worstWorkspaceMs,
                loadStats.attempts
            )
        }
    }

    private func configureDebugStressWorkspaceLayout(
        _ workspace: Workspace,
        paneCount: Int,
        tabsPerPane: Int
    ) async -> Bool {
        guard let topLeftPanelId = workspace.focusedTerminalPanel?.id ?? workspace.focusedPanelId else {
            return false
        }
        guard let topRight = workspace.newTerminalSplit(
            from: topLeftPanelId,
            orientation: .horizontal,
            focus: false
        ) else {
            return false
        }
        await Task.yield()
        guard workspace.newTerminalSplit(
            from: topLeftPanelId,
            orientation: .vertical,
            focus: false
        ) != nil else {
            return false
        }
        await Task.yield()
        guard workspace.newTerminalSplit(
            from: topRight.id,
            orientation: .vertical,
            focus: false
        ) != nil else {
            return false
        }
        await Task.yield()

        let paneIds = workspace.bonsplitController.allPaneIds
        guard paneIds.count == paneCount else { return false }

        let additionalTabsPerPane = max(0, tabsPerPane - 1)
        if additionalTabsPerPane > 0 {
            for (paneIndex, paneId) in paneIds.enumerated() {
                for tabOffset in 0..<additionalTabsPerPane {
                    guard workspace.newTerminalSurface(inPane: paneId, focus: false) != nil else {
                        return false
                    }
                    if ((tabOffset + 1) % debugStressYieldInterval) == 0 {
                        await Task.yield()
                    }
                }
                if ((paneIndex + 1) % debugStressYieldInterval) == 0 {
                    await Task.yield()
                }
            }
        }

        return true
    }

    private struct DebugStressSurfaceLoadStats {
        let pendingSurfaces: Int
        let loadedPanels: Int
        let failedPanels: Int
        let attempts: Int
        let elapsedMs: Double
    }

    private struct DebugStressTerminalLoadTarget {
        let workspace: Workspace
        let paneId: PaneID
        let tabId: TabID
        let panelId: UUID
    }

    private func waitForDebugStressCondition(
        timeout: TimeInterval,
        installObservers: (@escaping () -> Void) -> [NSObjectProtocol],
        evaluate: @escaping () -> Bool
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            var observers: [NSObjectProtocol] = []
            var timeoutWorkItem: DispatchWorkItem?
            var finished = false

            func cleanup() {
                observers.forEach { NotificationCenter.default.removeObserver($0) }
                observers.removeAll()
                timeoutWorkItem?.cancel()
                timeoutWorkItem = nil
            }

            func finish(_ result: Bool) {
                guard !finished else { return }
                finished = true
                cleanup()
                continuation.resume(returning: result)
            }

            let trigger = {
                if evaluate() {
                    finish(true)
                }
            }

            observers = installObservers {
                DispatchQueue.main.async {
                    trigger()
                }
            }
            let workItem = DispatchWorkItem {
                finish(evaluate())
            }
            timeoutWorkItem = workItem
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: workItem)
            trigger()
        }
    }

    private func loadAllDebugStressWorkspacesForTerminalSurfaceReadiness(
        _ workspaces: [Workspace],
        tabManager: TabManager
    ) async -> DebugStressSurfaceLoadStats {
        guard !workspaces.isEmpty else {
            return DebugStressSurfaceLoadStats(
                pendingSurfaces: 0,
                loadedPanels: 0,
                failedPanels: 0,
                attempts: 0,
                elapsedMs: 0
            )
        }

        let retainedWorkspaceIds = Set(workspaces.map(\.id))
        let loadStart = ProcessInfo.processInfo.systemUptime
        var attempts = 0
        var queuedTargets: [DebugStressTerminalLoadTarget] = []
        queuedTargets.reserveCapacity(
            workspaces.count * debugStressPaneCount * debugStressTabsPerPane
        )

        tabManager.retainDebugWorkspaceLoads(for: retainedWorkspaceIds)
        defer { tabManager.releaseDebugWorkspaceLoads(for: retainedWorkspaceIds) }

        await Task.yield()
        forceDebugStressVisibleLayout()
        let mountedWorkspaceCount = await waitForDebugStressMountedWorkspaces(workspaces)

        for (workspaceIndex, workspace) in workspaces.enumerated() {
            for paneId in workspace.bonsplitController.allPaneIds {
                for tab in workspace.bonsplitController.tabs(inPane: paneId) {
                    guard let panelId = workspace.panelIdFromSurfaceId(tab.id),
                          workspace.panel(for: tab.id) is TerminalPanel else {
                        continue
                    }
                    if workspace.preloadTerminalPanelForDebugStress(tabId: tab.id, inPane: paneId) != nil {
                        queuedTargets.append(
                            DebugStressTerminalLoadTarget(
                                workspace: workspace,
                                paneId: paneId,
                                tabId: tab.id,
                                panelId: panelId
                            )
                        )
                        attempts += 1
                    }
                }
            }

            cmuxDebugLog(
                "stress.setup.queue workspace=\(workspaceIndex + 1)/\(workspaces.count) " +
                "mounted=\(mountedWorkspaceCount)/\(workspaces.count) queued=\(queuedTargets.count)"
            )
            await Task.yield()
        }

        let waitResult = await waitForDebugStressTerminalPanelSurfaces(queuedTargets)
        attempts += waitResult.attempts
        let failedPanels = waitResult.pendingTargets.count
        let loadedPanels = max(0, queuedTargets.count - failedPanels)
        for target in waitResult.pendingTargets {
            cmuxDebugLog(
                "stress.setup.surfaceTimeout workspace=\(target.workspace.id.uuidString.prefix(5)) " +
                "panel=\(target.panelId.uuidString.prefix(5)) pane=\(target.paneId.id.uuidString.prefix(5))"
            )
        }

        let elapsedMs = (ProcessInfo.processInfo.systemUptime - loadStart) * 1000.0
        return DebugStressSurfaceLoadStats(
            pendingSurfaces: pendingDebugTerminalSurfaceCount(in: workspaces),
            loadedPanels: loadedPanels,
            failedPanels: failedPanels,
            attempts: attempts,
            elapsedMs: elapsedMs
        )
    }

    private func waitForDebugStressMountedWorkspaces(_ workspaces: [Workspace]) async -> Int {
        guard !workspaces.isEmpty else { return 0 }
        var mountedWorkspaceCount = 0
        let selectedWorkspaceId = tabManager?.selectedTabId

        let updateMountedCount = { [self] in
            self.forceDebugStressVisibleLayout()
            mountedWorkspaceCount = 0
            for workspace in workspaces {
                if workspace.id == selectedWorkspaceId {
                    workspace.scheduleDebugStressTerminalGeometryReconcile()
                } else {
                    workspace.panels.values.compactMap { $0 as? TerminalPanel }.forEach { $0.surface.requestBackgroundSurfaceStartIfNeeded() }
                }
                if workspace.panels.values.contains(where: { panel in
                    guard let terminalPanel = panel as? TerminalPanel else { return false }
                    return terminalPanel.hostedView.superview != nil || terminalPanel.surface.surface != nil
                }) {
                    mountedWorkspaceCount += 1
                }
            }
        }
        let _ = await waitForDebugStressCondition(
            timeout: 0.25,
            installObservers: { trigger in
                [
                    NotificationCenter.default.addObserver(
                        forName: .terminalSurfaceDidBecomeReady,
                        object: nil,
                        queue: .main
                    ) { _ in
                        trigger()
                    },
                    NotificationCenter.default.addObserver(
                        forName: .terminalSurfaceHostedViewDidMoveToWindow,
                        object: nil,
                        queue: .main
                    ) { _ in
                        trigger()
                    },
                    NotificationCenter.default.addObserver(
                        forName: NSWindow.didUpdateNotification,
                        object: nil,
                        queue: .main
                    ) { _ in
                        trigger()
                    }
                ]
            },
            evaluate: {
                updateMountedCount()
                return mountedWorkspaceCount == workspaces.count
            }
        )

        cmuxDebugLog("stress.setup.mount mounted=\(mountedWorkspaceCount)/\(workspaces.count)")
        return mountedWorkspaceCount
    }

    private func waitForDebugStressTerminalPanelSurfaces(
        _ targets: [DebugStressTerminalLoadTarget]
    ) async -> (pendingTargets: [DebugStressTerminalLoadTarget], attempts: Int) {
        guard !targets.isEmpty else {
            return (pendingTargets: [], attempts: 0)
        }

        let deadline = Date().addingTimeInterval(debugStressSurfaceLoadTimeoutSeconds)
        let selectedWorkspaceId = tabManager?.selectedTabId
        var pendingTargets = targets
        var attempts = 0
        var eventCount = 0

        func refreshPendingTargets() {
            self.forceDebugStressVisibleLayout()
            var nextPending: [DebugStressTerminalLoadTarget] = []
            nextPending.reserveCapacity(pendingTargets.count)
            var startedThisPass = 0

            for target in pendingTargets {
                guard let terminalPanel = target.workspace.panel(for: target.tabId) as? TerminalPanel else {
                    nextPending.append(target)
                    continue
                }
                if terminalPanel.surface.surface != nil {
                    continue
                }

                let hostedView = terminalPanel.hostedView
                let shouldReconcileVisibleSelection =
                    target.workspace.id == selectedWorkspaceId &&
                    terminalPanel.surface.isViewInWindow &&
                    hostedView.superview != nil

                if shouldReconcileVisibleSelection {
                    target.workspace.scheduleDebugStressTerminalGeometryReconcile()
                    terminalPanel.requestViewReattach()
                }
                terminalPanel.surface.requestBackgroundSurfaceStartIfNeeded()
                startedThisPass += 1
                nextPending.append(target)
            }

            eventCount += 1
            if nextPending.count != pendingTargets.count || startedThisPass > 0 || eventCount == 1 {
                cmuxDebugLog(
                    "stress.setup.await event=\(eventCount) pending=\(nextPending.count) " +
                    "started=\(startedThisPass)"
                )
            }
            attempts += startedThisPass
            pendingTargets = nextPending
        }
        refreshPendingTargets()
        let remaining = deadline.timeIntervalSinceNow
        if remaining > 0, !pendingTargets.isEmpty {
            let _ = await waitForDebugStressCondition(
                timeout: remaining,
                installObservers: { trigger in
                    [
                        NotificationCenter.default.addObserver(
                            forName: .terminalSurfaceDidBecomeReady,
                            object: nil,
                            queue: .main
                        ) { _ in
                            trigger()
                        },
                        NotificationCenter.default.addObserver(
                            forName: .terminalSurfaceHostedViewDidMoveToWindow,
                            object: nil,
                            queue: .main
                        ) { _ in
                            trigger()
                        },
                        NotificationCenter.default.addObserver(
                            forName: NSWindow.didUpdateNotification,
                            object: nil,
                            queue: .main
                        ) { _ in
                            trigger()
                        }
                    ]
                },
                evaluate: {
                    refreshPendingTargets()
                    return pendingTargets.isEmpty
                }
            )
        }

        return (pendingTargets: pendingTargets, attempts: attempts)
    }

    private func forceDebugStressVisibleLayout() {
        if let activeWindow = NSApp.keyWindow ?? NSApp.mainWindow {
            activeWindow.contentView?.layoutSubtreeIfNeeded()
            activeWindow.contentView?.displayIfNeeded()
            return
        }

        for (windowIndex, window) in NSApp.windows.enumerated() {
            window.contentView?.layoutSubtreeIfNeeded()
            if windowIndex == 0 {
                window.contentView?.displayIfNeeded()
            }
        }
    }

    private func pendingDebugTerminalSurfaceCount(in workspaces: [Workspace]) -> Int {
        var pending = 0
        for workspace in workspaces {
            for panel in workspace.panels.values {
                guard let terminalPanel = panel as? TerminalPanel else { continue }
                if terminalPanel.surface.surface == nil {
                    pending += 1
                }
            }
        }
        return pending
    }

    private func debugStressLagSnapshot() -> (
        workspaceCount: Int,
        terminalPanelCount: Int,
        loadedSurfaceCount: Int,
        selectedWorkspace: String
    ) {
        guard let tabManager else {
            return (0, 0, 0, "nil")
        }
        var terminalPanelCount = 0
        var loadedSurfaceCount = 0
        for workspace in tabManager.tabs {
            for panel in workspace.panels.values {
                guard let terminalPanel = panel as? TerminalPanel else { continue }
                terminalPanelCount += 1
                if terminalPanel.surface.surface != nil {
                    loadedSurfaceCount += 1
                }
            }
        }
        let selectedWorkspace = tabManager.selectedTabId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        return (
            tabManager.tabs.count,
            terminalPanelCount,
            loadedSurfaceCount,
            selectedWorkspace
        )
    }

    private func logSlowShortcutMonitorLatencyIfNeeded(
        event: NSEvent,
        handledByShortcut: Bool,
        elapsedMs: Double
    ) {
        guard debugStressLagProbeEnabled else { return }
        guard event.type == .keyDown else { return }

        let normalizedFlags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        let isPlainTyping = normalizedFlags.isDisjoint(with: [.command, .control, .option])
        let thresholdMs: Double = event.isARepeat ? 1.5 : (isPlainTyping ? 2.5 : 6.0)
        guard elapsedMs >= thresholdMs else { return }

        let snapshot = debugStressLagSnapshot()
        cmuxDebugLog(
            "stress.inputLag path=appMonitor ms=\(String(format: "%.2f", elapsedMs)) " +
            "threshold=\(String(format: "%.2f", thresholdMs)) handled=\(handledByShortcut ? 1 : 0) " +
            "plain=\(isPlainTyping ? 1 : 0) repeat=\(event.isARepeat ? 1 : 0) keyCode=\(event.keyCode) " +
            "mods=\(event.modifierFlags.rawValue) workspaces=\(snapshot.workspaceCount) " +
            "terminals=\(snapshot.terminalPanelCount) surfacesReady=\(snapshot.loadedSurfaceCount) " +
            "selected=\(snapshot.selectedWorkspace)"
        )
    }

    @objc func triggerSentryTestCrash(_ sender: Any?) {
        guard SentrySDK.isEnabled else { return }
        SentrySDK.crash()
    }
#endif

#if DEBUG
    private func setupJumpUnreadUITestIfNeeded() {
        guard !didSetupJumpUnreadUITest else { return }
        didSetupJumpUnreadUITest = true
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" else { return }
        guard let notificationStore else { return }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                // In UI tests, the initial SwiftUI `WindowGroup` window can lag behind launch. Wait for a
                // registered main terminal window context so notifications can be routed back correctly.
                let deadline = Date().addingTimeInterval(8.0)
                @MainActor func waitForContext(_ completion: @escaping (MainWindowContext) -> Void) {
                    if let context = self.mainWindowContexts.values.first,
                       context.window != nil {
                        completion(context)
                        return
                    }
                    guard Date() < deadline else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                        Task { @MainActor in
                            waitForContext(completion)
                        }
                    }
                }

                waitForContext { context in
                    let tabManager = context.tabManager
                    let initialIndex = tabManager.tabs.firstIndex(where: { $0.id == tabManager.selectedTabId }) ?? 0
                    guard let tab = tabManager.addWorkspaceIfActive() else { return }
                    guard let initialPanelId = tab.focusedPanelId else { return }

                    _ = tabManager.newSplit(tabId: tab.id, surfaceId: initialPanelId, direction: .right)
                    guard let targetPanelId = tab.focusedPanelId else { return }
                    // Find another panel that's not the currently focused one
                    let otherPanelId = tab.panels.keys.first(where: { $0 != targetPanelId })
                    if let otherPanelId {
                        tab.focusPanel(otherPanelId)
                    }

                    // Avoid flakiness in the VM where focus can lag selection by a tick, which would
                    // cause notification suppression to incorrectly drop this UI-test notification.
                    let prevOverride = AppFocusState.overrideIsFocused
                    AppFocusState.overrideIsFocused = false
                    notificationStore.addNotification(
                        tabId: tab.id,
                        surfaceId: targetPanelId,
                        title: "JumpToUnread",
                        subtitle: "",
                        body: ""
                    )
                    AppFocusState.overrideIsFocused = prevOverride

                    self.writeJumpUnreadTestData([
                        "expectedTabId": tab.id.uuidString,
                        "expectedSurfaceId": targetPanelId.uuidString
                    ])

                    tabManager.selectTab(at: initialIndex)
                }
            }
        }
    }

    func recordJumpToUnreadFocus(tabId: UUID, surfaceId: UUID) {
        writeJumpUnreadTestData([
            "focusedTabId": tabId.uuidString,
            "focusedSurfaceId": surfaceId.uuidString
        ])
    }

    func armJumpUnreadFocusRecord(tabId: UUID, surfaceId: UUID) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_JUMP_UNREAD_PATH"], !path.isEmpty else { return }
        jumpUnreadFocusExpectation = (tabId: tabId, surfaceId: surfaceId)
        installJumpUnreadFocusObserverIfNeeded()
    }

    func recordJumpUnreadFocusIfExpected(tabId: UUID, surfaceId: UUID) {
        guard let expectation = jumpUnreadFocusExpectation else { return }
        guard expectation.tabId == tabId && expectation.surfaceId == surfaceId else { return }
        jumpUnreadFocusExpectation = nil
        recordJumpToUnreadFocus(tabId: tabId, surfaceId: surfaceId)
        if let jumpUnreadFocusObserver {
            NotificationCenter.default.removeObserver(jumpUnreadFocusObserver)
            self.jumpUnreadFocusObserver = nil
        }
    }

    private func installJumpUnreadFocusObserverIfNeeded() {
        guard jumpUnreadFocusObserver == nil else { return }
        jumpUnreadFocusObserver = NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let tabId = notification.userInfo?[GhosttyNotificationKey.tabId] as? UUID else { return }
            guard let surfaceId = notification.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID else { return }
            self.recordJumpUnreadFocusIfExpected(tabId: tabId, surfaceId: surfaceId)
        }
    }

    func writeJumpUnreadTestData(_ updates: [String: String]) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_JUMP_UNREAD_PATH"], !path.isEmpty else { return }
        var payload = loadJumpUnreadTestData(at: path)
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func loadJumpUnreadTestData(at path: String) -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }

    private func setupGotoSplitUITestIfNeeded() {
        guard !didSetupGotoSplitUITest else { return }
        didSetupGotoSplitUITest = true
        let env = ProcessInfo.processInfo.environment
        if env["CMUX_UI_TEST_GOTO_SPLIT_RECORD_ONLY"] == "1" {
            installGotoSplitUITestFocusObserversIfNeeded()
            startGotoSplitRecordOnlyRecorder()
            return
        }
        guard env["CMUX_UI_TEST_GOTO_SPLIT_SETUP"] == "1" else { return }
        guard tabManager != nil else { return }

        let useGhosttyConfig = env["CMUX_UI_TEST_GOTO_SPLIT_USE_GHOSTTY_CONFIG"] == "1"

        if useGhosttyConfig {
            // Keep the test hermetic: ensure the app does not accidentally pass using a persisted
            // KeyboardShortcutSettings override instead of the Ghostty config-trigger path.
            UserDefaults.standard.removeObject(forKey: KeyboardShortcutSettings.focusLeftKey)
            UserDefaults.standard.removeObject(forKey: KeyboardShortcutSettings.focusRightKey)
            UserDefaults.standard.removeObject(forKey: KeyboardShortcutSettings.focusUpKey)
            UserDefaults.standard.removeObject(forKey: KeyboardShortcutSettings.focusDownKey)
        } else {
            // For this UI test we want a letter-based shortcut (Cmd+Ctrl+H) to drive pane navigation,
            // since arrow keys can't be recorded by the shortcut recorder.
            KeyboardShortcutSettings.setShortcut(
                StoredShortcut(key: "h", command: true, shift: false, option: false, control: true),
                for: .focusLeft
            )
            KeyboardShortcutSettings.setShortcut(
                StoredShortcut(key: "l", command: true, shift: false, option: false, control: true),
                for: .focusRight
            )
            KeyboardShortcutSettings.setShortcut(
                StoredShortcut(key: "k", command: true, shift: false, option: false, control: true),
                for: .focusUp
            )
            KeyboardShortcutSettings.setShortcut(
                StoredShortcut(key: "j", command: true, shift: false, option: false, control: true),
                for: .focusDown
            )
        }

        installGotoSplitUITestFocusObserversIfNeeded()

        // On the VM, launching/initializing multiple windows can occasionally take longer than a
        // few seconds; keep the deadline generous so the test doesn't flake.
        let deadline = Date().addingTimeInterval(20.0)
        func hasMainTerminalWindow() -> Bool {
            NSApp.windows.contains { window in
                guard let raw = window.identifier?.rawValue else { return false }
                return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
            }
        }

        func runSetupWhenWindowReady() {
            guard Date() < deadline else {
                writeGotoSplitTestData(["setupError": "Timed out waiting for main window"])
                return
            }
            guard hasMainTerminalWindow() else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    runSetupWhenWindowReady()
                }
                return
            }
            guard let tabManager = self.tabManager else { return }

            let layout = env["CMUX_UI_TEST_GOTO_SPLIT_LAYOUT"]?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            if layout == "three_pane_terminal" {
                GotoSplitCycleUITestSupport().setupThreePaneTerminalLayout(
                    tabManager: tabManager,
                    previousShortcutDisplay: ghosttyGotoSplitPreviousShortcut?.displayString ?? "",
                    nextShortcutDisplay: ghosttyGotoSplitNextShortcut?.displayString ?? ""
                )
                return
            }

            guard let tab = tabManager.addWorkspaceIfActive() else { return }
            guard let initialPanelId = tab.focusedPanelId else {
                self.writeGotoSplitTestData(["setupError": "Missing initial panel id"])
                return
            }

            let requestedBrowserURL = env["CMUX_UI_TEST_GOTO_SPLIT_BROWSER_URL"]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let url = requestedBrowserURL.flatMap { rawURL in
                guard !rawURL.isEmpty else { return nil }
                return URL(string: rawURL)
            } ?? URL(string: "https://example.com")
            guard let url else {
                self.writeGotoSplitTestData(["setupError": "Invalid browser URL"])
                return
            }
            guard let browserPanelId = tabManager.newBrowserSplit(
                tabId: tab.id,
                fromPanelId: initialPanelId,
                orientation: .horizontal,
                url: url
            ) else {
                self.writeGotoSplitTestData(["setupError": "Failed to create browser split"])
                return
            }

            self.focusWebViewForGotoSplitUITest(tab: tab, browserPanelId: browserPanelId)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard self != nil else { return }
            runSetupWhenWindowReady()
        }
    }

    private func setupBonsplitTabDragUITestIfNeeded() {
        guard !didSetupBonsplitTabDragUITest else { return }
        didSetupBonsplitTabDragUITest = true
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_BONSPLIT_TAB_DRAG_SETUP"] == "1" else { return }
        guard tabManager != nil else { return }
        let startWithHiddenSidebar = env["CMUX_UI_TEST_BONSPLIT_START_WITH_HIDDEN_SIDEBAR"] == "1"
        let showRightSidebar = env["CMUX_UI_TEST_BONSPLIT_SHOW_RIGHT_SIDEBAR"] == "1"
        let fourTabSetup = env["CMUX_UI_TEST_BONSPLIT_FOUR_TAB_SETUP"] == "1"

        let deadline = Date().addingTimeInterval(20.0)
        func mainWindowContextForUITest() -> (window: NSWindow, context: MainWindowContext)? {
            for window in NSApp.windows {
                guard let raw = window.identifier?.rawValue else { continue }
                guard raw == "cmux.main" || raw.hasPrefix("cmux.main.") else { continue }
                guard let context = self.contextForMainTerminalWindow(window),
                      context.fileExplorerState != nil else {
                    continue
                }
                return (window, context)
            }
            return nil
        }

        func runSetupWhenWindowReady() {
            guard Date() < deadline else {
                writeBonsplitTabDragUITestData(["setupError": "Timed out waiting for main window"])
                return
            }
            guard let (mainWindow, context) = mainWindowContextForUITest() else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    runSetupWhenWindowReady()
                }
                return
            }

            let screenFrame = mainWindow.screen?.visibleFrame ?? NSScreen.main?.visibleFrame
            if let screenFrame {
                let targetSize: NSSize
                if let rawSize = env["CMUX_UI_TEST_BONSPLIT_WINDOW_SIZE"] {
                    let parts = rawSize
                        .split(separator: "x", maxSplits: 1)
                        .compactMap { Double(String($0).trimmingCharacters(in: .whitespacesAndNewlines)) }
                    if parts.count == 2 {
                        targetSize = NSSize(
                            width: min(max(320, parts[0]), screenFrame.width - 80),
                            height: min(max(240, parts[1]), screenFrame.height - 80)
                        )
                    } else {
                        targetSize = NSSize(width: min(960, screenFrame.width - 80), height: min(720, screenFrame.height - 80))
                    }
                } else {
                    targetSize = NSSize(width: min(960, screenFrame.width - 80), height: min(720, screenFrame.height - 80))
                }
                let targetOrigin = NSPoint(
                    x: screenFrame.minX + 40,
                    y: screenFrame.maxY - 40 - targetSize.height
                )
                let targetFrame = NSRect(origin: targetOrigin, size: targetSize)
                if !mainWindow.frame.equalTo(targetFrame) {
                    mainWindow.setFrame(targetFrame, display: true)
                }
            }
            let tabManager = context.tabManager
            guard let workspace = tabManager.selectedWorkspace ?? tabManager.tabs.first,
                  let alphaPanelId = workspace.focusedPanelId else {
                self.writeBonsplitTabDragUITestData(["setupError": "Missing initial workspace or panel"])
                return
            }

            let workspaceTitle = "UITest Workspace"
            let alphaTitle = "UITest Alpha"
            let betaTitle = "UITest Beta"
            let gammaTitle = "UITest Gamma"
            let deltaTitle = "UITest Delta"
            tabManager.setCustomTitle(tabId: workspace.id, title: workspaceTitle)
            workspace.setPanelCustomTitle(panelId: alphaPanelId, title: alphaTitle)
            tabManager.newSurface()

            guard let betaPanelId = workspace.focusedPanelId, betaPanelId != alphaPanelId else {
                self.writeBonsplitTabDragUITestData(["setupError": "Failed to create second surface"])
                return
            }

            workspace.setPanelCustomTitle(panelId: betaPanelId, title: betaTitle)
            var gammaPanelId: UUID?
            var deltaPanelId: UUID?
            if fourTabSetup {
                tabManager.newSurface()
                guard let createdGammaPanelId = workspace.focusedPanelId,
                      createdGammaPanelId != alphaPanelId,
                      createdGammaPanelId != betaPanelId else {
                    self.writeBonsplitTabDragUITestData(["setupError": "Failed to create third surface"])
                    return
                }
                gammaPanelId = createdGammaPanelId
                workspace.setPanelCustomTitle(panelId: createdGammaPanelId, title: gammaTitle)

                tabManager.newSurface()
                guard let createdDeltaPanelId = workspace.focusedPanelId,
                      createdDeltaPanelId != alphaPanelId,
                      createdDeltaPanelId != betaPanelId,
                      createdDeltaPanelId != createdGammaPanelId else {
                    self.writeBonsplitTabDragUITestData(["setupError": "Failed to create fourth surface"])
                    return
                }
                deltaPanelId = createdDeltaPanelId
                workspace.setPanelCustomTitle(panelId: createdDeltaPanelId, title: deltaTitle)
            }
            if let rawActionButtonCount = env["CMUX_UI_TEST_BONSPLIT_ACTION_BUTTON_COUNT"],
               let requestedActionButtonCount = Int(rawActionButtonCount),
               requestedActionButtonCount > 0 {
                guard let cmuxConfigStore = context.cmuxConfigStore else {
                    self.writeBonsplitTabDragUITestData(["setupError": "Missing cmux config store"])
                    return
                }
                let actionButtonCount = min(requestedActionButtonCount, 32)
                let buttons = (1...actionButtonCount).map { index in
                    let actionTitle = String(
                        format: String(
                            localized: "uiTest.bonsplit.action.title",
                            defaultValue: "UITest Action %lld"
                        ),
                        Int64(index)
                    )
                    return CmuxSurfaceTabBarButton.actionReference(
                        "cmux-ui-test-action-\(index)",
                        title: actionTitle,
                        icon: .symbol("circle.fill"),
                        tooltip: actionTitle
                    )
                }
                workspace.applySurfaceTabBarButtons(
                    buttons,
                    sourcePath: nil,
                    globalConfigPath: cmuxConfigStore.globalConfigPath,
                    terminalCommandSourcePaths: [:],
                    workspaceCommands: [:]
                )
            }
            if startWithHiddenSidebar {
                context.sidebarState.setVisible(false)
            }
            if env["CMUX_UI_TEST_BONSPLIT_CLOUD_WORKSPACE"] == "1" {
                // Binds the workspace to a Cloud machine without a transport, so the
                // Cloud pane destinations (CloudSurfaceDropGate) cover its tab strips.
                workspace.cloudVMBinding = WorkspaceCloudVMBinding(vmID: "ui-test-cloud-vm", isBase: false)
            }
            if showRightSidebar {
                guard let fileExplorerState = context.fileExplorerState else {
                    self.writeBonsplitTabDragUITestData(["setupError": "Missing right sidebar state"])
                    return
                }
                fileExplorerState.mode = env["CMUX_UI_TEST_BONSPLIT_RIGHT_SIDEBAR_MODE"]
                    .flatMap(RightSidebarMode.init(rawValue:)) ?? .files
                fileExplorerState.setVisible(true)
            }
            self.writeBonsplitTabDragUITestData([
                "ready": "1",
                "sidebarVisible": startWithHiddenSidebar ? "0" : "1",
                "rightSidebarVisible": context.fileExplorerState?.isVisible == true ? "1" : "0",
                "cloudWorkspace": workspace.isManagedCloudVMWorkspace ? "1" : "0",
                "workspaceId": workspace.id.uuidString,
                "workspaceTitle": workspaceTitle,
                "alphaTitle": alphaTitle,
                "betaTitle": betaTitle,
                "gammaTitle": fourTabSetup ? gammaTitle : "",
                "deltaTitle": fourTabSetup ? deltaTitle : "",
                "alphaPanelId": alphaPanelId.uuidString,
                "betaPanelId": betaPanelId.uuidString,
                "gammaPanelId": gammaPanelId?.uuidString ?? "",
                "deltaPanelId": deltaPanelId?.uuidString ?? "",
            ])
            self.startBonsplitTabDragUITestRecorder(
                workspaceId: workspace.id,
                alphaPanelId: alphaPanelId,
                betaPanelId: betaPanelId
            )
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            guard self != nil else { return }
            runSetupWhenWindowReady()
        }
    }

    private func setupTerminalViewportUITestIfNeeded() {
        guard !didSetupTerminalViewportUITest else { return }
        let env = ProcessInfo.processInfo.environment
        guard TerminalViewportUITestRecorder.isEnabled(environment: env) else { return }
        didSetupTerminalViewportUITest = true

        terminalViewportUITestRecorder?.stop()
        terminalViewportUITestRecorder = TerminalViewportUITestRecorder(environment: env) { [weak self] in
            guard let self else { return [] }
            return Array(self.mainWindowContexts.values)
        }
        terminalViewportUITestRecorder?.start()
    }

    private func bonsplitTabDragUITestDataPath() -> String? {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_BONSPLIT_TAB_DRAG_SETUP"] == "1",
              let path = env["CMUX_UI_TEST_BONSPLIT_TAB_DRAG_PATH"],
              !path.isEmpty else {
            return nil
        }
        return path
    }

    private func startBonsplitTabDragUITestRecorder(
        workspaceId: UUID,
        alphaPanelId: UUID,
        betaPanelId: UUID
    ) {
        bonsplitTabDragUITestRecorder?.cancel()
        bonsplitTabDragUITestRecorder = nil

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.recordBonsplitTabDragUITestState(
                workspaceId: workspaceId,
                alphaPanelId: alphaPanelId,
                betaPanelId: betaPanelId
            )
        }
        bonsplitTabDragUITestRecorder = timer
        timer.resume()
    }

    private func recordBonsplitTabDragUITestState(
        workspaceId: UUID,
        alphaPanelId: UUID,
        betaPanelId: UUID
    ) {
        guard let tabManager else { return }
        guard let workspace = (tabManager.tabs.first { $0.id == workspaceId } ?? tabManager.selectedWorkspace ?? tabManager.tabs.first) else {
            return
        }

        let trackedPaneId = workspace.paneId(forPanelId: alphaPanelId)
            ?? workspace.paneId(forPanelId: betaPanelId)
            ?? workspace.bonsplitController.focusedPaneId
            ?? workspace.bonsplitController.allPaneIds.first
        guard let trackedPaneId else { return }

        let titles: [String] = workspace.bonsplitController.tabs(inPane: trackedPaneId).compactMap { tab in
            guard let panelId = workspace.panelIdFromSurfaceId(tab.id) else { return nil }
            return workspace.panelTitle(panelId: panelId)
        }
        let selectedTitle = workspace.bonsplitController.selectedTab(inPane: trackedPaneId)
            .flatMap { workspace.panelIdFromSurfaceId($0.id) }
            .flatMap { workspace.panelTitle(panelId: $0) } ?? ""

        writeBonsplitTabDragUITestData([
            "trackedPaneId": trackedPaneId.description,
            "trackedPaneTabTitles": titles.joined(separator: "|"),
            "trackedPaneTabCount": String(titles.count),
            "trackedPaneSelectedTitle": selectedTitle,
        ])
    }

    private func writeBonsplitTabDragUITestData(_ updates: [String: String]) {
        guard let path = bonsplitTabDragUITestDataPath() else { return }
        var payload = loadBonsplitTabDragUITestData(at: path)
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func loadBonsplitTabDragUITestData(at path: String) -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }
    private func isGotoSplitUITestRecordingEnabled() -> Bool {
        let env = ProcessInfo.processInfo.environment
        return env["CMUX_UI_TEST_GOTO_SPLIT_SETUP"] == "1" || env["CMUX_UI_TEST_GOTO_SPLIT_RECORD_ONLY"] == "1"
    }

    private func gotoSplitUITestDataPath() -> String? {
        guard isGotoSplitUITestRecordingEnabled() else { return nil }
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_GOTO_SPLIT_PATH"], !path.isEmpty else { return nil }
        return path
    }

    private func gotoSplitFindStateSnapshot(for workspace: Workspace) -> [String: String] {
        var updates: [String: String] = [
            "focusedPaneId": workspace.bonsplitController.focusedPaneId?.description ?? ""
        ]

        if let focusedPanelId = workspace.focusedPanelId {
            updates["focusedPanelId"] = focusedPanelId.uuidString
            if let terminal = workspace.focusedTerminalInputTarget()?.panel {
                updates["focusedPanelKind"] = "terminal"
                updates["focusedTerminalFindNeedle"] = terminal.searchState?.needle ?? ""
                updates["focusedBrowserFindNeedle"] = ""
            } else if let browser = workspace.browserPanel(for: focusedPanelId) {
                updates["focusedPanelKind"] = "browser"
                updates["focusedBrowserFindNeedle"] = browser.searchState?.needle ?? ""
                updates["focusedTerminalFindNeedle"] = ""
            } else {
                updates["focusedPanelKind"] = "other"
                updates["focusedTerminalFindNeedle"] = ""
                updates["focusedBrowserFindNeedle"] = ""
            }
        } else {
            updates["focusedPanelId"] = ""
            updates["focusedPanelKind"] = "none"
            updates["focusedTerminalFindNeedle"] = ""
            updates["focusedBrowserFindNeedle"] = ""
        }

        let terminalWithFind = workspace.panels.values
            .compactMap { $0 as? TerminalPanel }
            .first(where: { $0.searchState != nil })
        updates["terminalFindPanelId"] = terminalWithFind?.id.uuidString ?? ""
        updates["terminalFindNeedle"] = terminalWithFind?.searchState?.needle ?? ""
        updates["terminalFindVisible"] = terminalWithFind == nil ? "false" : "true"

        let browserWithFind = workspace.panels.values
            .compactMap { $0 as? BrowserPanel }
            .first(where: { $0.searchState != nil })
        updates["browserFindPanelId"] = browserWithFind?.id.uuidString ?? ""
        updates["browserFindNeedle"] = browserWithFind?.searchState?.needle ?? ""
        updates["browserFindSelected"] = browserWithFind?.searchState?.selected.map {
            String($0 + 1)
        } ?? ""
        updates["browserFindTotal"] = browserWithFind?.searchState?.total.map(String.init) ?? ""
        updates["browserFindVisible"] = browserWithFind == nil ? "false" : "true"

        let currentResponder = (NSApp.keyWindow ?? NSApp.mainWindow)?.firstResponder
        updates["firstResponderTerminalPanelId"] =
            currentResponder
                .cmuxStrictOwningGhosttyView()?
                .terminalSurface?.id.uuidString ?? ""

        updates.merge(cmuxFindResponderSnapshot()) { _, new in new }
        return updates
    }

    private func focusWebViewForGotoSplitUITest(tab: Workspace, browserPanelId: UUID) {
        guard let browserPanel = tab.browserPanel(for: browserPanelId) else {
            writeGotoSplitTestData([
                "webViewFocused": "false",
                "setupError": "Browser panel missing"
            ])
            return
        }

        var resolved = false
        var observers: [NSObjectProtocol] = []
        var panelsCancellable: AnyCancellable?

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            panelsCancellable?.cancel()
        }

        func recordFocusedState() {
            guard !resolved else { return }
            guard let panel = tab.browserPanel(for: browserPanelId) else {
                resolved = true
                cleanup()
                writeGotoSplitTestData([
                    "webViewFocused": "false",
                    "setupError": "Browser panel missing"
                ])
                return
            }

            tab.focusPanel(browserPanelId)

            guard isWebViewFocused(panel),
                  let (browserPaneId, terminalPaneId) = paneIdsForGotoSplitUITest(
                    tab: tab,
                    browserPanelId: browserPanelId
                  ) else {
                return
            }

            resolved = true
            cleanup()
            self.startGotoSplitUITestRecorder(browserPanelId: browserPanelId)
            writeGotoSplitTestData([
                "browserPanelId": browserPanelId.uuidString,
                "browserPaneId": browserPaneId.description,
                "terminalPaneId": terminalPaneId.description,
                "initialPaneCount": String(tab.bonsplitController.allPaneIds.count),
                "focusedPaneId": tab.bonsplitController.focusedPaneId?.description ?? "",
                "ghosttyGotoSplitLeftShortcut": ghosttyGotoSplitLeftShortcut?.displayString ?? "",
                "ghosttyGotoSplitRightShortcut": ghosttyGotoSplitRightShortcut?.displayString ?? "",
                "ghosttyGotoSplitUpShortcut": ghosttyGotoSplitUpShortcut?.displayString ?? "",
                "ghosttyGotoSplitDownShortcut": ghosttyGotoSplitDownShortcut?.displayString ?? "",
                "ghosttyGotoSplitPreviousShortcut": ghosttyGotoSplitPreviousShortcut?.displayString ?? "",
                "ghosttyGotoSplitNextShortcut": ghosttyGotoSplitNextShortcut?.displayString ?? "",
                "webViewFocused": "true"
            ])
            if ProcessInfo.processInfo.environment["CMUX_UI_TEST_GOTO_SPLIT_INPUT_SETUP"] == "1" {
                setupFocusedInputForGotoSplitUITest(panel: panel)
            }
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: .browserDidBecomeFirstResponderWebView,
            object: nil,
            queue: .main
        ) { _ in
            recordFocusedState()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { note in
            guard let surfaceId = note.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID,
                  surfaceId == browserPanelId else { return }
            recordFocusedState()
        })
        panelsCancellable = tab.panelsPublisher
            .map { _ in () }
            .sink { _ in recordFocusedState() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6.0) { [weak self] in
            guard let self else { return }
            if !resolved {
                cleanup()
                self.writeGotoSplitTestData([
                    "webViewFocused": "false",
                    "setupError": "Timed out waiting for WKWebView focus"
                ])
            }
        }

        recordFocusedState()
    }

    private func startGotoSplitUITestRecorder(browserPanelId: UUID) {
        guard isGotoSplitUITestRecordingEnabled() else { return }
        gotoSplitUITestRecorder?.cancel()
        gotoSplitUITestRecorder = nil

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            self?.recordGotoSplitUITestState(browserPanelId: browserPanelId)
        }
        gotoSplitUITestRecorder = timer
        timer.resume()
    }

    private func startGotoSplitRecordOnlyRecorder() {
        guard isGotoSplitUITestRecordingEnabled() else { return }
        gotoSplitUITestRecorder?.cancel()
        gotoSplitUITestRecorder = nil

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, let workspace = self.tabManager?.selectedWorkspace else { return }
                self.writeGotoSplitTestData(self.gotoSplitFindStateSnapshot(for: workspace))
            }
        }
        gotoSplitUITestRecorder = timer
        timer.resume()
    }

    private func recordGotoSplitUITestState(browserPanelId: UUID) {
        guard let tabManager,
              let workspace = tabManager.selectedWorkspace,
              let browserPanel = workspace.browserPanel(for: browserPanelId) else {
            return
        }

        var updates = gotoSplitFindStateSnapshot(for: workspace)
        updates["browserPageTitle"] = browserPanel.webView.title?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        updates["browserPageURL"] = browserPanel.preferredURLStringForOmnibar() ?? ""
        updates["browserFocusModeActive"] = browserPanel.isBrowserFocusModeActive ? "true" : "false"
        updates["browserFocusModeExitArmed"] = browserPanel.isBrowserFocusModeExitArmed ? "true" : "false"
        writeGotoSplitTestData(updates)
    }

    private func paneIdsForGotoSplitUITest(tab: Workspace, browserPanelId: UUID) -> (browser: PaneID, terminal: PaneID)? {
        let paneIds = tab.bonsplitController.allPaneIds
        guard paneIds.count >= 2 else { return nil }

        var browserPane: PaneID?
        var terminalPane: PaneID?
        for paneId in paneIds {
            guard let selected = tab.bonsplitController.selectedTab(inPane: paneId),
                  let panelId = tab.panelIdFromSurfaceId(selected.id) else { continue }
            if panelId == browserPanelId {
                browserPane = paneId
            } else if terminalPane == nil {
                terminalPane = paneId
            }
        }

        guard let browserPane, let terminalPane else { return nil }
        return (browserPane, terminalPane)
    }

    private func installGotoSplitUITestFocusObserversIfNeeded() {
        guard gotoSplitUITestObservers.isEmpty else { return }

        gotoSplitUITestObservers.append(NotificationCenter.default.addObserver(
            forName: .browserFocusAddressBar,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let panelId = notification.object as? UUID else { return }
            self.recordGotoSplitUITestWebViewFocus(panelId: panelId, key: "webViewFocusedAfterAddressBarFocus")
            self.recordGotoSplitUITestActiveElement(panelId: panelId, keyPrefix: "addressBarFocus")
        })

        gotoSplitUITestObservers.append(NotificationCenter.default.addObserver(
            forName: .browserDidExitAddressBar,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let panelId = notification.object as? UUID else { return }
            self.recordGotoSplitUITestWebViewFocus(panelId: panelId, key: "webViewFocusedAfterAddressBarExit")
            self.recordGotoSplitUITestActiveElement(panelId: panelId, keyPrefix: "addressBarExit")
        })

    }

    private func recordGotoSplitUITestWebViewFocus(panelId: UUID, key: String) {
        guard let tabManager,
              let tab = tabManager.selectedWorkspace,
              let panel = tab.browserPanel(for: panelId) else {
            return
        }

        guard key.contains("Exit") else {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.writeGotoSplitTestData([
                    key: self.isWebViewFocused(panel) ? "true" : "false",
                    "\(key)PanelId": panelId.uuidString
                ])
            }
            return
        }

        var resolved = false
        var observers: [NSObjectProtocol] = []
        var panelsCancellable: AnyCancellable?

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            panelsCancellable?.cancel()
            panelsCancellable = nil
        }

        @MainActor
        func finish(with focused: Bool) {
            guard !resolved else { return }
            resolved = true
            cleanup()
            self.writeGotoSplitTestData([
                key: focused ? "true" : "false",
                "\(key)PanelId": panelId.uuidString
            ])
        }

        @MainActor
        func evaluate() {
            guard !resolved,
                  let currentTabManager = self.tabManager,
                  let currentTab = currentTabManager.selectedWorkspace,
                  let currentPanel = currentTab.browserPanel(for: panelId) else {
                return
            }
            guard self.isWebViewFocused(currentPanel) else { return }
            finish(with: true)
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: .browserDidBecomeFirstResponderWebView,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard notification.object as? WKWebView === panel.webView else { return }
            Task { @MainActor in evaluate() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let surfaceId = notification.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID,
                  surfaceId == panelId else { return }
            Task { @MainActor in evaluate() }
        })
        panelsCancellable = tab.panelsPublisher
            .map { _ in () }
            .sink { _ in
                Task { @MainActor in evaluate() }
            }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard !resolved else { return }
                let focused = (self.tabManager?.selectedWorkspace?.browserPanel(for: panelId)).map(self.isWebViewFocused) ?? false
                finish(with: focused)
            }
        }
        Task { @MainActor in evaluate() }
    }

    private func setupFocusedInputForGotoSplitUITest(panel: BrowserPanel) {
        let script = """
        (() => {
          const snapshot = () => {
            const active = document.activeElement;
            return {
              focused: false,
              id: "",
              secondaryId: "",
              secondaryCenterX: -1,
              secondaryCenterY: -1,
              activeId: active && typeof active.id === "string" ? active.id : "",
              activeTag: active && active.tagName ? active.tagName.toLowerCase() : "",
              trackerInstalled: window.__cmuxAddressBarFocusTrackerInstalled === true,
              trackedStateId:
                window.__cmuxAddressBarFocusState &&
                typeof window.__cmuxAddressBarFocusState.id === "string"
                  ? window.__cmuxAddressBarFocusState.id
                  : "",
              readyState: String(document.readyState || "")
            };
          };
          const seed = () => {
            const ensureInput = (id, value) => {
              const existing = document.getElementById(id);
              const input = (existing && existing.tagName && existing.tagName.toLowerCase() === "input")
                ? existing
                : (() => {
                    const created = document.createElement("input");
                    created.id = id;
                    created.type = "text";
                    created.value = value;
                    return created;
                  })();
              input.autocapitalize = "off";
              input.autocomplete = "off";
              input.spellcheck = false;
              input.style.display = "block";
              input.style.width = "100%";
              input.style.margin = "0";
              input.style.padding = "8px 10px";
              input.style.border = "1px solid #5f6368";
              input.style.borderRadius = "6px";
              input.style.boxSizing = "border-box";
              input.style.fontSize = "14px";
              input.style.fontFamily = "system-ui, -apple-system, sans-serif";
              input.style.background = "white";
              input.style.color = "black";
              return input;
            };

            let container = document.getElementById("cmux-ui-test-focus-container");
            if (!container || !container.tagName || container.tagName.toLowerCase() !== "div") {
              container = document.createElement("div");
              container.id = "cmux-ui-test-focus-container";
              document.body.appendChild(container);
            }
            container.style.position = "fixed";
            container.style.left = "24px";
            container.style.top = "24px";
            container.style.width = "min(520px, calc(100vw - 48px))";
            container.style.display = "grid";
            container.style.rowGap = "12px";
            container.style.padding = "12px";
            container.style.background = "rgba(255,255,255,0.92)";
            container.style.border = "1px solid rgba(95,99,104,0.55)";
            container.style.borderRadius = "8px";
            container.style.boxShadow = "0 2px 10px rgba(0,0,0,0.2)";
            container.style.zIndex = "2147483647";

            const input = ensureInput("cmux-ui-test-focus-input", "cmux-ui-focus-primary");
            const secondaryInput = ensureInput("cmux-ui-test-focus-input-secondary", "cmux-ui-focus-secondary");
            if (input.parentElement !== container) {
              container.appendChild(input);
            }
            if (secondaryInput.parentElement !== container) {
              container.appendChild(secondaryInput);
            }

            input.focus({ preventScroll: true });
            if (typeof input.setSelectionRange === "function") {
              const end = input.value.length;
              input.setSelectionRange(end, end);
            }

            let trackedFocusId = input.getAttribute("data-cmux-addressbar-focus-id");
            if (!trackedFocusId) {
              trackedFocusId = "cmux-ui-test-focus-input-tracked";
              input.setAttribute("data-cmux-addressbar-focus-id", trackedFocusId);
            }
            const selectionStart = typeof input.selectionStart === "number" ? input.selectionStart : null;
            const selectionEnd = typeof input.selectionEnd === "number" ? input.selectionEnd : null;
            if (
              !window.__cmuxAddressBarFocusState ||
              typeof window.__cmuxAddressBarFocusState.id !== "string" ||
              window.__cmuxAddressBarFocusState.id !== trackedFocusId
            ) {
              window.__cmuxAddressBarFocusState = { id: trackedFocusId, selectionStart, selectionEnd };
            }

            const secondaryRect = secondaryInput.getBoundingClientRect();
            const viewportWidth = Math.max(Number(window.innerWidth) || 0, 1);
            const viewportHeight = Math.max(Number(window.innerHeight) || 0, 1);
            const secondaryCenterX = Math.min(
              0.98,
              Math.max(0.02, (secondaryRect.left + (secondaryRect.width / 2)) / viewportWidth)
            );
            const secondaryCenterY = Math.min(
              0.98,
              Math.max(0.02, (secondaryRect.top + (secondaryRect.height / 2)) / viewportHeight)
            );
            const active = document.activeElement;
            return {
              focused: active === input,
              id: input.id || "",
              secondaryId: secondaryInput.id || "",
              secondaryCenterX,
              secondaryCenterY,
              activeId: active && typeof active.id === "string" ? active.id : "",
              activeTag: active && active.tagName ? active.tagName.toLowerCase() : "",
              trackerInstalled: window.__cmuxAddressBarFocusTrackerInstalled === true,
              trackedStateId:
                window.__cmuxAddressBarFocusState &&
                typeof window.__cmuxAddressBarFocusState.id === "string"
                  ? window.__cmuxAddressBarFocusState.id
                  : "",
              readyState: String(document.readyState || "")
            };
          };
          const ready = () =>
            window.__cmuxAddressBarFocusTrackerInstalled === true &&
            String(document.readyState || "") === "complete";

          if (ready()) {
            try {
              return seed();
            } catch (_) {
              return snapshot();
            }
          }

          return new Promise((resolve) => {
            let finished = false;
            let observer = null;
            const cleanups = [];
            const finish = (value) => {
              if (finished) return;
              finished = true;
              if (observer) observer.disconnect();
              for (const cleanup of cleanups) {
                try { cleanup(); } catch (_) {}
              }
              resolve(value);
            };
            const maybeFinish = () => {
              if (!ready()) return;
              try {
                finish(seed());
              } catch (_) {
                finish(snapshot());
              }
            };
            const addListener = (target, eventName, options) => {
              if (!target || typeof target.addEventListener !== "function") return;
              const handler = () => maybeFinish();
              target.addEventListener(eventName, handler, options);
              cleanups.push(() => target.removeEventListener(eventName, handler, options));
            };
            try {
              observer = new MutationObserver(() => maybeFinish());
              observer.observe(document.documentElement || document, {
                childList: true,
                subtree: true,
                attributes: true,
                characterData: true
              });
            } catch (_) {}
            addListener(document, "readystatechange", true);
            addListener(window, "load", true);
            const timeoutId = window.setTimeout(() => finish(snapshot()), 4000);
            cleanups.push(() => window.clearTimeout(timeoutId));
            maybeFinish();
          });
        })();
        """

        panel.webView.evaluateJavaScript(script) { [weak self] result, _ in
            guard let self else { return }
            let payload = result as? [String: Any]
            let focused = (payload?["focused"] as? Bool) ?? false
            let inputId = (payload?["id"] as? String) ?? ""
            let secondaryInputId = (payload?["secondaryId"] as? String) ?? ""
            let secondaryCenterX = (payload?["secondaryCenterX"] as? NSNumber)?.doubleValue ?? -1
            let secondaryCenterY = (payload?["secondaryCenterY"] as? NSNumber)?.doubleValue ?? -1
            let activeId = (payload?["activeId"] as? String) ?? ""
            let trackerInstalled = (payload?["trackerInstalled"] as? Bool) ?? false
            let trackedStateId = (payload?["trackedStateId"] as? String) ?? ""
            let readyState = (payload?["readyState"] as? String) ?? ""
            var secondaryClickOffsetX = -1.0
            var secondaryClickOffsetY = -1.0
            if let window = panel.webView.window {
                let webFrame = panel.webView.convert(panel.webView.bounds, to: nil)
                let contentHeight = Double(window.contentView?.bounds.height ?? 0)
                if webFrame.width > 1,
                   webFrame.height > 1,
                   contentHeight > 1,
                   secondaryCenterX > 0,
                   secondaryCenterX < 1,
                   secondaryCenterY > 0,
                   secondaryCenterY < 1 {
                    let xInContent = Double(webFrame.minX) + (secondaryCenterX * Double(webFrame.width))
                    let yFromTopInWeb = secondaryCenterY * Double(webFrame.height)
                    let yInContent = Double(webFrame.maxY) - yFromTopInWeb
                    let yFromTopInContent = contentHeight - yInContent
                    let titlebarHeight = max(0, Double(window.frame.height) - contentHeight)
                    secondaryClickOffsetX = xInContent
                    secondaryClickOffsetY = titlebarHeight + yFromTopInContent
                }
            }
            if focused,
               !inputId.isEmpty,
               !secondaryInputId.isEmpty,
               inputId == activeId,
               trackerInstalled,
               !trackedStateId.isEmpty,
               secondaryCenterX > 0,
               secondaryCenterX < 1,
               secondaryCenterY > 0,
               secondaryCenterY < 1,
               secondaryClickOffsetX > 0,
               secondaryClickOffsetY > 0 {
                self.writeGotoSplitTestData([
                    "webInputFocusSeeded": "true",
                    "webInputFocusElementId": inputId,
                    "webInputFocusSecondaryElementId": secondaryInputId,
                    "webInputFocusSecondaryCenterX": "\(secondaryCenterX)",
                    "webInputFocusSecondaryCenterY": "\(secondaryCenterY)",
                    "webInputFocusSecondaryClickOffsetX": "\(secondaryClickOffsetX)",
                    "webInputFocusSecondaryClickOffsetY": "\(secondaryClickOffsetY)",
                    "webInputFocusActiveElementId": activeId,
                    "webInputFocusTrackerInstalled": trackerInstalled ? "true" : "false",
                    "webInputFocusTrackedStateId": trackedStateId,
                    "webInputFocusReadyState": readyState
                ])
                return
            }
            self.writeGotoSplitTestData([
                "webInputFocusSeeded": "false",
                "setupError": "Timed out focusing page input for omnibar restore test"
            ])
        }
    }

    private func recordGotoSplitUITestActiveElement(panelId: UUID, keyPrefix: String) {
        guard let tabManager,
              let tab = tabManager.selectedWorkspace,
              let panel = tab.browserPanel(for: panelId) else {
            return
        }

        let expectedInputId = keyPrefix == "addressBarExit" ? gotoSplitUITestExpectedInputId() : nil
        let capture: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.evaluateGotoSplitUITestActiveElement(
                panel: panel,
                awaitingInputId: expectedInputId
            ) { snapshot in
                self.writeGotoSplitTestData([
                    "\(keyPrefix)PanelId": panelId.uuidString,
                    "\(keyPrefix)ActiveElementId": snapshot["id"] ?? "",
                    "\(keyPrefix)ActiveElementTag": snapshot["tag"] ?? "",
                    "\(keyPrefix)ActiveElementType": snapshot["type"] ?? "",
                    "\(keyPrefix)ActiveElementEditable": snapshot["editable"] ?? "false",
                    "\(keyPrefix)TrackedFocusStateId": snapshot["trackedFocusStateId"] ?? "",
                    "\(keyPrefix)FocusTrackerInstalled": snapshot["focusTrackerInstalled"] ?? "false"
                ])
            }
        }

        if expectedInputId == nil {
            DispatchQueue.main.async {
                Task { @MainActor in capture() }
            }
        } else {
            Task { @MainActor in capture() }
        }
    }

    private func evaluateGotoSplitUITestActiveElement(
        panel: BrowserPanel,
        awaitingInputId: String? = nil,
        completion: @escaping ([String: String]) -> Void
    ) {
        let expectedInputIdLiteral = awaitingInputId?.javaScriptStringLiteral ?? "null"
        let script = """
        (() => {
          const expectedInputId = \(expectedInputIdLiteral);
          const snapshot = () => {
            try {
              const active = document.activeElement;
              if (!active) {
                return {
                  id: "",
                  tag: "",
                  type: "",
                  editable: "false",
                  trackedFocusStateId: "",
                  focusTrackerInstalled: window.__cmuxAddressBarFocusTrackerInstalled === true ? "true" : "false"
                };
              }
              const tag = (active.tagName || "").toLowerCase();
              const type = (active.type || "").toLowerCase();
              const editable =
                !!active.isContentEditable ||
                tag === "textarea" ||
                (tag === "input" && type !== "hidden");
              return {
                id: typeof active.id === "string" ? active.id : "",
                tag,
                type,
                editable: editable ? "true" : "false",
                trackedFocusStateId:
                  window.__cmuxAddressBarFocusState &&
                  typeof window.__cmuxAddressBarFocusState.id === "string"
                    ? window.__cmuxAddressBarFocusState.id
                    : "",
                focusTrackerInstalled:
                  window.__cmuxAddressBarFocusTrackerInstalled === true ? "true" : "false"
              };
            } catch (_) {
              return {
                id: "",
                tag: "",
                type: "",
                editable: "false",
                trackedFocusStateId: "",
                focusTrackerInstalled: "false"
              };
            }
          };
          const matchesExpectation = (state) =>
            !expectedInputId || (typeof expectedInputId === "string" && state.id === expectedInputId);

          const initial = snapshot();
          if (matchesExpectation(initial)) {
            return initial;
          }

          return new Promise((resolve) => {
            let finished = false;
            let observer = null;
            const cleanups = [];
            const finish = (value) => {
              if (finished) return;
              finished = true;
              if (observer) observer.disconnect();
              for (const cleanup of cleanups) {
                try { cleanup(); } catch (_) {}
              }
              resolve(value);
            };
            const maybeFinish = () => {
              const state = snapshot();
              if (matchesExpectation(state)) {
                finish(state);
              }
            };
            const addListener = (target, eventName, options) => {
              if (!target || typeof target.addEventListener !== "function") return;
              const handler = () => maybeFinish();
              target.addEventListener(eventName, handler, options);
              cleanups.push(() => target.removeEventListener(eventName, handler, options));
            };
            try {
              observer = new MutationObserver(() => maybeFinish());
              observer.observe(document.documentElement || document, {
                childList: true,
                subtree: true,
                attributes: true,
                characterData: true
              });
            } catch (_) {}
            addListener(document, "focusin", true);
            addListener(document, "focusout", true);
            addListener(document, "selectionchange", true);
            addListener(document, "readystatechange", true);
            addListener(window, "load", true);
            const timeoutId = window.setTimeout(() => finish(snapshot()), 1500);
            cleanups.push(() => window.clearTimeout(timeoutId));
            maybeFinish();
          });
        })();
        """

        panel.webView.evaluateJavaScript(script) { result, _ in
            let payload = result as? [String: Any]
            completion([
                "id": (payload?["id"] as? String) ?? "",
                "tag": (payload?["tag"] as? String) ?? "",
                "type": (payload?["type"] as? String) ?? "",
                "editable": (payload?["editable"] as? String) ?? "false",
                "trackedFocusStateId": (payload?["trackedFocusStateId"] as? String) ?? "",
                "focusTrackerInstalled": (payload?["focusTrackerInstalled"] as? String) ?? "false"
            ])
        }
    }

    private func gotoSplitUITestExpectedInputId() -> String? {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_GOTO_SPLIT_PATH"], !path.isEmpty else { return nil }
        return loadGotoSplitTestData(at: path)["webInputFocusElementId"]
    }

    private func recordGotoSplitMoveIfNeeded(direction: NavigationDirection) {
        guard isGotoSplitUITestRecordingEnabled() else { return }
        guard let tabManager, let workspace = tabManager.selectedWorkspace else { return }

        let directionValue: String
        switch direction {
        case .left:
            directionValue = "left"
        case .right:
            directionValue = "right"
        case .up:
            directionValue = "up"
        case .down:
            directionValue = "down"
        }

        var updates = gotoSplitFindStateSnapshot(for: workspace)
        updates["lastMoveDirection"] = directionValue
        writeGotoSplitTestData(updates)
    }

    private func recordGotoSplitSplitIfNeeded(direction: SplitDirection) {
        guard isGotoSplitUITestRecordingEnabled() else { return }
        guard let workspace = tabManager?.selectedWorkspace else { return }

        let directionValue: String
        switch direction {
        case .left:
            directionValue = "left"
        case .right:
            directionValue = "right"
        case .up:
            directionValue = "up"
        case .down:
            directionValue = "down"
        }

        var updates = gotoSplitFindStateSnapshot(for: workspace)
        updates["lastSplitDirection"] = directionValue
        updates["paneCountAfterSplit"] = String(workspace.bonsplitController.allPaneIds.count)
        writeGotoSplitTestData(updates)
    }

    private func recordGotoSplitZoomIfNeeded(tabManager: TabManager? = nil) {
        guard isGotoSplitUITestRecordingEnabled() else { return }
        guard let workspace = (tabManager ?? self.tabManager)?.selectedWorkspace else { return }

        func snapshot(for workspace: Workspace) -> ([String: String], Bool) {
            let browserPanel = workspace.panels.values.compactMap { $0 as? BrowserPanel }.first
            let otherTerminal = workspace.panels.values.compactMap { $0 as? TerminalPanel }.first
            let browserSnapshot = browserPanel.flatMap { BrowserWindowPortalRegistry.debugSnapshot(for: $0.webView) }

            var updates = self.gotoSplitFindStateSnapshot(for: workspace)
            updates["splitZoomedAfterToggle"] = workspace.bonsplitController.isSplitZoomed ? "true" : "false"
            updates["zoomedPaneIdAfterToggle"] = workspace.bonsplitController.zoomedPaneId?.description ?? ""
            updates["browserPanelIdAfterToggle"] = browserPanel?.id.uuidString ?? ""
            updates["browserContainerHiddenAfterToggle"] = browserSnapshot.map { $0.containerHidden ? "true" : "false" } ?? ""
            updates["browserVisibleFlagAfterToggle"] = browserSnapshot.map { $0.visibleInUI ? "true" : "false" } ?? ""
            updates["browserFrameAfterToggle"] = browserSnapshot.map {
                String(
                    format: "%.1f,%.1f %.1fx%.1f",
                    $0.frameInWindow.origin.x,
                    $0.frameInWindow.origin.y,
                    $0.frameInWindow.size.width,
                    $0.frameInWindow.size.height
                )
            } ?? ""
            updates["otherTerminalPanelIdAfterToggle"] = otherTerminal?.id.uuidString ?? ""
            updates["otherTerminalHostHiddenAfterToggle"] = otherTerminal.map { $0.hostedView.isHidden ? "true" : "false" } ?? ""
            updates["otherTerminalVisibleFlagAfterToggle"] = otherTerminal.map { $0.hostedView.debugPortalVisibleInUI ? "true" : "false" } ?? ""
            updates["otherTerminalFrameAfterToggle"] = otherTerminal.map {
                let frame = $0.hostedView.debugPortalFrameInWindow
                return String(
                    format: "%.1f,%.1f %.1fx%.1f",
                    frame.origin.x,
                    frame.origin.y,
                    frame.size.width,
                    frame.size.height
                )
            } ?? ""

            let settled: Bool = {
                if workspace.bonsplitController.isSplitZoomed {
                    if let focusedPanelId = workspace.focusedPanelId,
                       workspace.terminalPanel(for: focusedPanelId) != nil {
                        guard let browserSnapshot else { return false }
                        return browserSnapshot.containerHidden && !browserSnapshot.visibleInUI
                    }
                    guard let otherTerminal else { return true }
                    return otherTerminal.hostedView.isHidden && !otherTerminal.hostedView.debugPortalVisibleInUI
                }
                let browserRestored = browserSnapshot.map { !$0.containerHidden && $0.visibleInUI } ?? true
                let terminalRestored = otherTerminal.map {
                    !$0.hostedView.isHidden && $0.hostedView.debugPortalVisibleInUI
                } ?? true
                return browserRestored && terminalRestored
            }()

            return (updates, settled)
        }

        var resolved = false
        var observers: [NSObjectProtocol] = []
        var panelsCancellable: AnyCancellable?

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            panelsCancellable?.cancel()
            panelsCancellable = nil
        }

        @MainActor
        func finish(with updates: [String: String]) {
            guard !resolved else { return }
            resolved = true
            cleanup()
            self.writeGotoSplitTestData(updates)
        }

        @MainActor
        func evaluate() {
            guard !resolved, let currentWorkspace = (tabManager ?? self.tabManager)?.selectedWorkspace else { return }
            let (updates, settled) = snapshot(for: currentWorkspace)
            guard settled else { return }
            finish(with: updates)
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceHostedViewDidMoveToWindow,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in evaluate() }
        })
        panelsCancellable = workspace.panelsPublisher
            .map { _ in () }
            .sink { _ in
                Task { @MainActor in evaluate() }
            }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                guard !resolved, let currentWorkspace = (tabManager ?? self.tabManager)?.selectedWorkspace else { return }
                finish(with: snapshot(for: currentWorkspace).0)
            }
        }
        Task { @MainActor in evaluate() }
    }

    private func writeGotoSplitTestData(_ updates: [String: String]) {
        guard let path = gotoSplitUITestDataPath() else { return }
        var payload = loadGotoSplitTestData(at: path)
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func loadGotoSplitTestData(at path: String) -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }

    private func setupMultiWindowNotificationsUITestIfNeeded() {
        guard !didSetupMultiWindowNotificationsUITest else { return }
        didSetupMultiWindowNotificationsUITest = true

        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_MULTI_WINDOW_NOTIF_SETUP"] == "1" else { return }
        guard let path = env["CMUX_UI_TEST_MULTI_WINDOW_NOTIF_PATH"], !path.isEmpty else { return }

        try? FileManager.default.removeItem(atPath: path)

        func waitForContexts(minCount: Int, _ completion: @escaping () -> Void) {
            let isReady = {
                self.mainWindowContexts.count >= minCount &&
                    self.mainWindowContexts.values.allSatisfy { $0.window != nil }
            }
            guard !isReady() else {
                completion()
                return
            }

            var resolved = false
            var observer: NSObjectProtocol?
            let finish = {
                guard !resolved else { return }
                resolved = true
                if let observer {
                    NotificationCenter.default.removeObserver(observer)
                }
                completion()
            }
            observer = NotificationCenter.default.addObserver(
                forName: .mainWindowContextsDidChange,
                object: self,
                queue: .main
            ) { _ in
                if isReady() {
                    finish()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
                if isReady() {
                    finish()
                } else if let observer, !resolved {
                    NotificationCenter.default.removeObserver(observer)
                }
            }
        }

        func waitForSurfaceId(
            on tabManager: TabManager,
            tabId: UUID,
            timeout: TimeInterval = 8.0,
            _ completion: @escaping (UUID) -> Void
        ) {
            func resolvedSurfaceId() -> UUID? {
                if let surfaceId = tabManager.focusedPanelId(for: tabId) {
                    return surfaceId
                }

                guard let workspace = tabManager.tabs.first(where: { $0.id == tabId }) else {
                    return nil
                }

                if let terminalPanelId = workspace.focusedTerminalPanel?.id {
                    return terminalPanelId
                }

                if let terminalPanelId = workspace.terminalPanelForConfigInheritance()?.id {
                    return terminalPanelId
                }

                return workspace.panels.values
                    .compactMap { ($0 as? TerminalPanel)?.id }
                    .sorted(by: { $0.uuidString < $1.uuidString })
                    .first
            }

            if let surfaceId = resolvedSurfaceId() {
                completion(surfaceId)
                return
            }

            var resolved = false
            var focusObserver: NSObjectProtocol?
            var surfaceReadyObserver: NSObjectProtocol?
            var tabsCancellable: AnyCancellable?
            var panelsCancellable: AnyCancellable?
            var observedWorkspaceId: UUID?

            func cleanup() {
                if let focusObserver {
                    NotificationCenter.default.removeObserver(focusObserver)
                }
                if let surfaceReadyObserver {
                    NotificationCenter.default.removeObserver(surfaceReadyObserver)
                }
                tabsCancellable?.cancel()
                panelsCancellable?.cancel()
            }

            func attemptResolve() {
                guard !resolved else { return }
                if let workspace = tabManager.tabs.first(where: { $0.id == tabId }),
                   observedWorkspaceId != workspace.id {
                    observedWorkspaceId = workspace.id
                    panelsCancellable?.cancel()
                    panelsCancellable = workspace.panelsPublisher
                        .map { _ in () }
                        .sink { _ in attemptResolve() }
                }
                if let surfaceId = resolvedSurfaceId() {
                    resolved = true
                    cleanup()
                    completion(surfaceId)
                }
            }

            tabsCancellable = tabManager.tabsPublisher
                .map { _ in () }
                .sink { _ in attemptResolve() }
            focusObserver = NotificationCenter.default.addObserver(
                forName: .ghosttyDidFocusSurface,
                object: nil,
                queue: .main
            ) { note in
                guard let candidateTabId = note.userInfo?[GhosttyNotificationKey.tabId] as? UUID,
                      candidateTabId == tabId else { return }
                attemptResolve()
            }
            surfaceReadyObserver = NotificationCenter.default.addObserver(
                forName: .terminalSurfaceDidBecomeReady,
                object: nil,
                queue: .main
            ) { note in
                guard let workspaceId = note.userInfo?["workspaceId"] as? UUID,
                      workspaceId == tabId else { return }
                attemptResolve()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                if !resolved {
                    cleanup()
                }
            }
            attemptResolve()
        }

        waitForContexts(minCount: 1) { [weak self] in
            guard let self else { return }
            guard let window1 = self.mainWindowContexts.values.first else { return }
            guard let tabId1 = window1.tabManager.selectedTabId ?? window1.tabManager.tabs.first?.id else { return }

            // Create a second main terminal window.
            self.openNewMainWindow(nil)

            waitForContexts(minCount: 2) { [weak self] in
                guard let self else { return }
                let contexts = Array(self.mainWindowContexts.values)
                guard let window2 = contexts.first(where: { $0.windowId != window1.windowId }) else { return }
                guard let tabId2 = window2.tabManager.selectedTabId ?? window2.tabManager.tabs.first?.id else { return }
                waitForSurfaceId(on: window1.tabManager, tabId: tabId1) { [weak self] surfaceId1 in
                    guard let self else { return }
                    waitForSurfaceId(on: window2.tabManager, tabId: tabId2) { [weak self] surfaceId2 in
                    guard let self else { return }
                    guard let store = self.notificationStore else { return }

                    // Ensure the target window is currently showing the Notifications overlay,
                    // so opening a notification must switch it back to the terminal UI.
                    window2.sidebarSelectionState.selection = .notifications

                    let fixture = self.makeMultiWindowNotificationUITestFixture(
                        first: (window1.tabManager, tabId1),
                        second: (window2.tabManager, tabId2),
                        store: store
                    )

                    self.writeMultiWindowNotificationTestData([
                        "window1Id": window1.windowId.uuidString,
                        "window2Id": window2.windowId.uuidString,
                        "window2InitialSidebarSelection": "notifications",
                        "tabId1": tabId1.uuidString,
                        "tabId2": tabId2.uuidString,
                        "surfaceId1": surfaceId1.uuidString,
                        "surfaceId2": surfaceId2.uuidString,
                        "notifId1": fixture.notification1?.id.uuidString ?? "",
                        "notifId2": fixture.notification2?.id.uuidString ?? "",
                        "workspaceTitle1": fixture.workspaceTitle1,
                        "workspaceTitle2": fixture.workspaceTitle2,
                        "expectedLatestWindowId": window1.windowId.uuidString,
                        "expectedLatestTabId": tabId1.uuidString,
                    ], at: path)
                    self.prepareMultiWindowNotificationSourceTerminalIfNeeded(
                        at: path,
                        windowId: window1.windowId,
                        tabManager: window1.tabManager,
                        tabId: tabId1,
                        surfaceId: surfaceId1
                    )
                    self.publishMultiWindowNotificationSocketStateIfNeeded(
                        at: path,
                        window1Id: window1.windowId,
                        window2Id: window2.windowId
                    )
                }
                }
            }
        }
    }

    private func prepareMultiWindowNotificationSourceTerminalIfNeeded(
        at path: String,
        windowId: UUID,
        tabManager: TabManager,
        tabId: UUID,
        surfaceId: UUID
    ) {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_NOTIFY_SOURCE_TERMINAL_READY"] == "1" else { return }

        writeMultiWindowNotificationTestData([
            "sourceTerminalReady": "pending",
            "sourceTerminalFocusFailure": "",
        ], at: path)

        let deadline = Date().addingTimeInterval(8.0)

        func publish(ready: Bool, failure: String = "") {
            writeMultiWindowNotificationTestData([
                "sourceTerminalReady": ready ? "1" : "0",
                "sourceTerminalFocusFailure": failure,
            ], at: path)
        }

        var resolved = false
        var observers: [NSObjectProtocol] = []
        var selectedTabCancellable: AnyCancellable?
        var panelsCancellable: AnyCancellable?

        func cleanup() {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
            observers.removeAll()
            selectedTabCancellable?.cancel()
            panelsCancellable?.cancel()
        }

        func attemptFocus() {
            guard !resolved else { return }
            guard let workspace = tabManager.tabs.first(where: { $0.id == tabId }) else {
                resolved = true
                cleanup()
                publish(ready: false, failure: "workspace_missing")
                return
            }
            panelsCancellable?.cancel()
            panelsCancellable = workspace.panelsPublisher
                .map { _ in () }
                .sink { _ in attemptFocus() }
            guard let terminalPanel = workspace.terminalPanel(for: surfaceId) else {
                resolved = true
                cleanup()
                publish(ready: false, failure: "terminal_missing")
                return
            }

            let isWindowFrontmost = {
                guard let window = self.mainWindow(for: windowId) else { return false }
                return NSApp.keyWindow === window || NSApp.mainWindow === window
            }()
            if isWindowFrontmost && terminalPanel.hostedView.isSurfaceViewFirstResponder() {
                resolved = true
                cleanup()
                publish(ready: true)
                return
            }

            guard Date() < deadline else {
                resolved = true
                cleanup()
                publish(
                    ready: false,
                    failure: isWindowFrontmost ? "terminal_not_first_responder" : "window_not_frontmost"
                )
                return
            }

            _ = self.focusMainWindow(windowId: windowId)
            if let tab = tabManager.tabs.first(where: { $0.id == tabId }) {
                tabManager.selectTab(tab)
                tabManager.focusSurface(tabId: tabId, surfaceId: surfaceId)
            }
        }

        observers.append(NotificationCenter.default.addObserver(
            forName: .mainWindowContextsDidChange,
            object: self,
            queue: .main
        ) { _ in
            attemptFocus()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidBecomeFirstResponderSurface,
            object: nil,
            queue: .main
        ) { note in
            guard let candidateTabId = note.userInfo?[GhosttyNotificationKey.tabId] as? UUID,
                  let candidateSurfaceId = note.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID,
                  candidateTabId == tabId,
                  candidateSurfaceId == surfaceId else { return }
            attemptFocus()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .ghosttyDidFocusSurface,
            object: nil,
            queue: .main
        ) { note in
            guard let candidateTabId = note.userInfo?[GhosttyNotificationKey.tabId] as? UUID,
                  let candidateSurfaceId = note.userInfo?[GhosttyNotificationKey.surfaceId] as? UUID,
                  candidateTabId == tabId,
                  candidateSurfaceId == surfaceId else { return }
            attemptFocus()
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .terminalSurfaceDidBecomeReady,
            object: nil,
            queue: .main
        ) { note in
            guard let workspaceId = note.userInfo?["workspaceId"] as? UUID,
                  let readySurfaceId = note.userInfo?["surfaceId"] as? UUID,
                  workspaceId == tabId,
                  readySurfaceId == surfaceId else { return }
            attemptFocus()
        })
        selectedTabCancellable = tabManager.selectedTabIdPublisher
            .map { _ in () }
            .sink { _ in attemptFocus() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0) {
            if !resolved {
                attemptFocus()
            }
        }
        attemptFocus()
    }

    private func runMultiWindowWindowRouteCLIIfNeeded(
        at path: String,
        window1Id: UUID,
        window2Id: UUID,
        socketPath: String
    ) {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_WINDOW_ROUTE_CLI"] == "1" else { return }
        let currentStatus = loadMultiWindowNotificationTestData(at: path)["windowRouteStatus"] ?? ""
        guard currentStatus.isEmpty else { return }

        let title = env["CMUX_UI_TEST_WINDOW_ROUTE_CLI_TITLE"] ?? "window-route-\(UUID().uuidString.prefix(8))"
        writeMultiWindowNotificationTestData([
            "windowRouteTitle": title,
            "windowRouteStatus": "pending",
            "windowRouteFailure": "",
        ], at: path)

        guard let cliURL = Bundle.main.resourceURL?.appendingPathComponent("bin/cmux"),
              FileManager.default.isExecutableFile(atPath: cliURL.path) else {
            writeMultiWindowNotificationTestData([
                "windowRouteStatus": "0",
                "windowRouteFailure": "missing_cli",
            ], at: path)
            return
        }

        let processEnv = env.merging([
            "CMUXTERM_CLI_RESPONSE_TIMEOUT_SEC": "6",
        ]) { _, new in new }

        let health = TerminalController.shared.socketListenerHealth(expectedSocketPath: socketPath)
        guard health.socketPathExists else {
            writeMultiWindowNotificationTestData([
                "windowRouteStatus": "0",
                "windowRouteFailure": "socket_not_ready",
            ], at: path)
            return
        }

        let router = MultiWindowRouter(
            cliURL: cliURL,
            socketPath: socketPath,
            environment: processEnv
        )
        // Inherits MainActor; each await runs the CLI off-main and the final
        // write lands back on main, matching the legacy queue hops.
        Task(priority: .userInitiated) { [weak self] in
            let create = await router.routeCapturingLaunchFailure(
                arguments: [
                    "new-workspace",
                    "--window",
                    window2Id.uuidString,
                    "--name",
                    title,
                    "--focus",
                    "false",
                ]
            )
            let window2List = await router.routeCapturingLaunchFailure(
                arguments: [
                    "--json",
                    "--id-format",
                    "uuids",
                    "list-workspaces",
                    "--window",
                    window2Id.uuidString,
                ]
            )
            let window1List = await router.routeCapturingLaunchFailure(
                arguments: [
                    "--json",
                    "--id-format",
                    "uuids",
                    "list-workspaces",
                    "--window",
                    window1Id.uuidString,
                ]
            )

            self?.writeMultiWindowNotificationTestData([
                "windowRouteStatus": "1",
                "windowRouteCreateStatus": String(create.terminationStatus),
                "windowRouteCreateStdout": create.stdout,
                "windowRouteCreateStderr": create.stderr,
                "windowRouteWindow2Status": String(window2List.terminationStatus),
                "windowRouteWindow2Stdout": window2List.stdout,
                "windowRouteWindow2Stderr": window2List.stderr,
                "windowRouteWindow1Status": String(window1List.terminationStatus),
                "windowRouteWindow1Stdout": window1List.stdout,
                "windowRouteWindow1Stderr": window1List.stderr,
            ], at: path)
        }
    }

    private func publishMultiWindowNotificationSocketStateIfNeeded(
        at path: String,
        window1Id: UUID? = nil,
        window2Id: UUID? = nil
    ) {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_SOCKET_SANITY"] == "1" else { return }

        guard let config = socketListenerConfigurationIfEnabled() else {
            writeMultiWindowNotificationTestData([
                "socketExpectedPath": env["CMUX_SOCKET_PATH"] ?? "",
                "socketMode": "off",
                "socketReady": "0",
                "socketPingResponse": "",
                "socketIsRunning": "0",
                "socketAcceptLoopAlive": "0",
                "socketPathMatches": "0",
                "socketPathExists": "0",
                "socketPathOwnedByListener": "0",
                "socketFailureSignals": "socket_disabled",
            ], at: path)
            return
        }

        writeMultiWindowNotificationTestData([
            "socketExpectedPath": config.preferredSocketPath,
            "socketMode": config.accessMode.rawValue,
            "socketReady": "pending",
            "socketPingResponse": "",
        ], at: path)

        let socketPath = config.preferredSocketPath
        let socketMode = config.accessMode.rawValue
        var observer: NSObjectProtocol?
        var timeoutWorkItem: DispatchWorkItem?

        func publishCurrentState(isTimedOut: Bool) {
            let health = TerminalController.shared.socketListenerHealth(expectedSocketPath: socketPath)
            let dataPath = path
            let socketTransport = self.socketTransport
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let pingResponse = health.isHealthy
                    ? socketTransport.probeCommand("ping", at: socketPath, timeout: 1.0)
                    : nil
                let isReady = health.isHealthy && pingResponse == "PONG"
                let failureSignals = {
                    var signals = health.failureSignals
                    if health.isHealthy && pingResponse != "PONG" {
                        signals.append("ping_timeout")
                    }
                    return signals.joined(separator: ",")
                }()

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.writeMultiWindowNotificationTestData([
                        "socketExpectedPath": socketPath,
                        "socketMode": socketMode,
                        "socketReady": isReady ? "1" : (isTimedOut ? "0" : "pending"),
                        "socketPingResponse": pingResponse ?? "",
                        "socketIsRunning": health.isRunning ? "1" : "0",
                        "socketAcceptLoopAlive": health.acceptLoopAlive ? "1" : "0",
                        "socketPathMatches": health.socketPathMatches ? "1" : "0",
                        "socketPathExists": health.socketPathExists ? "1" : "0",
                        "socketPathOwnedByListener": health.socketPathOwnedByListener ? "1" : "0",
                        "socketFailureSignals": failureSignals,
                    ], at: dataPath)
                    if isReady, let window1Id, let window2Id {
                        self.runMultiWindowWindowRouteCLIIfNeeded(
                            at: dataPath,
                            window1Id: window1Id,
                            window2Id: window2Id,
                            socketPath: socketPath
                        )
                    }
                    guard isReady || isTimedOut else { return }
                    timeoutWorkItem?.cancel()
                    if let observer {
                        NotificationCenter.default.removeObserver(observer)
                    }
                }
            }
        }

        observer = NotificationCenter.default.addObserver(
            forName: .socketListenerDidStart,
            object: TerminalController.shared,
            queue: .main
        ) { notification in
            let startedPath = notification.userInfo?["path"] as? String
            guard startedPath == socketPath else { return }
            publishCurrentState(isTimedOut: false)
        }

        let timeout = DispatchWorkItem {
            publishCurrentState(isTimedOut: true)
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 20.0, execute: timeout)

        restartSocketListenerIfEnabled(source: "uiTest.multiWindowNotifications.setup")
        publishCurrentState(isTimedOut: false)
    }

    private func writeMultiWindowNotificationTestData(_ updates: [String: String], at path: String) {
        var payload = loadMultiWindowNotificationTestData(at: path)
        for (key, value) in updates {
            payload[key] = value
        }
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    private func loadMultiWindowNotificationTestData(at path: String) -> [String: String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: String] else {
            return [:]
        }
        return object
    }

    func recordMultiWindowNotificationFocusIfNeeded(
        windowId: UUID,
        tabId: UUID,
        surfaceId: UUID?,
        sidebarSelection: SidebarSelection
    ) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_MULTI_WINDOW_NOTIF_PATH"], !path.isEmpty else { return }
        let sidebarSelectionString: String = {
            switch sidebarSelection {
            case .tabs: return "tabs"
            case .notifications: return "notifications"
            case .home: return "home"
            }
        }()
        writeMultiWindowNotificationTestData([
            "focusToken": UUID().uuidString,
            "focusedWindowId": windowId.uuidString,
            "focusedTabId": tabId.uuidString,
            "focusedSurfaceId": surfaceId?.uuidString ?? "",
            "focusedSidebarSelection": sidebarSelectionString,
        ], at: path)
    }
#endif

    func attachUpdateAccessory(to window: NSWindow) {
        titlebarAccessoryController.start()
        titlebarAccessoryController.attach(to: window)
    }

    // Satisfies CmuxAppKitSupportUI's WindowDecorating seam (see extension below).
    func applyWindowDecorations(to window: NSWindow) {
        windowDecorationsController.apply(to: window)
    }

    func toggleNotificationsPopover(animated: Bool = true, anchorView: NSView? = nil) {
        titlebarAccessoryController.toggleNotificationsPopover(animated: animated, anchorView: anchorView)
    }

    @discardableResult
    func dismissNotificationsPopoverIfShown() -> Bool {
        titlebarAccessoryController.dismissNotificationsPopoverIfShown()
    }

    func isNotificationsPopoverShown() -> Bool {
        titlebarAccessoryController.isNotificationsPopoverShown()
    }

    /// Forwards to `notificationNavigation` (the extracted
    /// `NotificationNavigationCoordinator`). The nil-store guard and the
    /// `#if DEBUG` UI-test recorder stay here because they read app-target state
    /// (`notificationStore`, the env-gated test sink). The coordinator returns
    /// the opened notification's id, which we re-resolve to the current store
    /// snapshot exactly as the legacy body did.
    @discardableResult
    func jumpToLatestUnread(
        excludingNotificationId excludedNotificationId: UUID? = nil,
        excludingWorkspaceId excludedWorkspaceId: UUID? = nil,
        excludingWindowDockTarget excludedWindowDockTarget: WindowDockUnreadTarget? = nil
    ) -> TerminalNotification? {
        guard let notificationStore else { return nil }
#if DEBUG
        if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
            writeJumpUnreadTestData([
                "jumpUnreadInvoked": "1",
                "jumpUnreadNotificationCount": String(notificationStore.notifications.count),
            ])
        }
#endif
        guard let openedId = notificationNavigation.jumpToLatestUnread(
            excludingNotificationId: excludedNotificationId,
            excludingWorkspaceId: excludedWorkspaceId,
            excludingWindowDockTarget: excludedWindowDockTarget
        ) else {
            return nil
        }
        return notificationStore.notifications.first(where: { $0.id == openedId })
    }

    /// Forwards to `notificationNavigation` (the extracted
    /// `NotificationNavigationCoordinator` and its `FocusedNotificationMarker`).
    /// The state machine and its workspace/store predicates now live in
    /// `CmuxNotifications`, reached through the `FocusedNotificationResolving`
    /// seam (see `AppDelegate+NotificationNavSeams.swift`). `preferredWindow` is
    /// passed through as the opaque resolver token.
    @discardableResult
    func toggleFocusedNotificationUnread(
        preferredWindow: NSWindow? = nil
    ) -> Bool {
        notificationNavigation.toggleFocusedNotificationUnread(preferredWindowToken: preferredWindow)
    }

    /// Forwards to `notificationNavigation`. The marker returns the opened
    /// notification id, which we re-resolve to the current store snapshot
    /// exactly as the legacy body did via `jumpToLatestUnread`.
    @discardableResult
    func markFocusedNotificationAsOldestUnreadAndJumpToNextLatestUnread(
        preferredWindow: NSWindow? = nil
    ) -> TerminalNotification? {
        guard let openedId = notificationNavigation
            .markFocusedNotificationAsOldestUnreadAndJumpToNextLatestUnread(preferredWindowToken: preferredWindow) else {
            return nil
        }
        return notificationStore?.notifications.first(where: { $0.id == openedId })
    }

    /// Installs the production responder guards plus the test window-routing override.
    static func installWindowResponderSwizzlesForTesting() {
        TextViewUndoRegistrationLifetime.install()
        _ = didInstallApplicationAccessibilitySwizzle
        _ = didInstallApplicationSendActionSwizzle
        _ = didInstallApplicationSendEventSwizzle
        _ = didInstallWindowKeyEquivalentSwizzle
        _ = didInstallWindowFirstResponderSwizzle
        _ = didInstallWindowSendEventSwizzle
        SwiftUIKeyViewProxyResponderGuard.install()
#if DEBUG
        installShortcutRoutingFocusedWindowSwizzleForTesting()
#endif
    }

#if DEBUG
    static func setWindowFirstResponderGuardTesting(currentEvent: NSEvent?, hitView: NSView?) {
        cmuxFirstResponderGuardCurrentEventOverride = currentEvent
        cmuxFirstResponderGuardHitViewOverride = hitView
    }

    static func clearWindowFirstResponderGuardTesting() {
        cmuxFirstResponderGuardCurrentEventOverride = nil
        cmuxFirstResponderGuardHitViewOverride = nil
    }
#endif

    /// Installs event routing and stale SwiftUI proxy guards once during application setup.
    private func installWindowResponderSwizzles() {
        TextViewUndoRegistrationLifetime.install()
        _ = Self.didInstallApplicationAccessibilitySwizzle
        _ = Self.didInstallApplicationSendActionSwizzle
        _ = Self.didInstallApplicationSendEventSwizzle
        _ = Self.didInstallWindowKeyEquivalentSwizzle
        _ = Self.didInstallWindowFirstResponderSwizzle
        _ = Self.didInstallWindowSendEventSwizzle
        SwiftUIKeyViewProxyResponderGuard.install()
    }

    private func installShortcutMonitor() {
        // Local monitor only receives events when app is active (not global)
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp, .flagsChanged, .systemDefined]
        ) { [weak self] event in
            guard let self else { return event }
            if ShortcutRecorderEventRouter.dispatchActiveRecordingEvent(
                event,
                preferredWindow: event.window ?? shortcutRoutingActiveWindow
            ) {
                return nil
            }
            if event.type == .systemDefined {
                return event
            }
            if event.type == .keyDown {
#if DEBUG
                let phaseTotalStart = ProcessInfo.processInfo.systemUptime
                let preludeStart = ProcessInfo.processInfo.systemUptime
                var preludeMs: Double = 0
                var shortcutMs: Double = 0
                CmuxTypingTiming.logEventDelay(path: "appMonitor", event: event)
                let shortcutMonitorTraceEnabled =
                    Self.shortcutMonitorTraceEnvironmentEnabled
                    || UserDefaults.standard.bool(forKey: "cmuxShortcutMonitorTrace")
                if shortcutMonitorTraceEnabled {
                    let frType = shortcutRoutingKeyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
                    cmuxDebugLog(
                        "monitor.keyDown: \(NSWindow.keyDescription(event)) fr=\(frType) addrBarId=\(self.browserAddressBarFocusedPanelId?.uuidString.prefix(8) ?? "nil") \(self.debugShortcutRouteSnapshot(event: event))"
                    )
                }
                if let probeKind = self.developerToolsShortcutProbeKind(event: event) {
                    self.logDeveloperToolsShortcutSnapshot(phase: "monitor.pre.\(probeKind)", event: event)
                }
                preludeMs = (ProcessInfo.processInfo.systemUptime - preludeStart) * 1000.0
                let shortcutTimingStart = CmuxTypingTiming.start()
#endif
                let shortcutStart = ProcessInfo.processInfo.systemUptime
                let handledByShortcut = cmuxCloseFocusedTerminalFindForEscape(event: event, appDelegate: self)
                    || self.handleCustomShortcut(event: event)
#if DEBUG
                shortcutMs = (ProcessInfo.processInfo.systemUptime - shortcutStart) * 1000.0
                CmuxTypingTiming.logDuration(
                    path: "appMonitor.handleCustomShortcut",
                    startedAt: shortcutTimingStart,
                    event: event,
                    extra: "handled=\(handledByShortcut ? 1 : 0)"
                )
                let shortcutElapsedMs = (ProcessInfo.processInfo.systemUptime - shortcutStart) * 1000.0
                self.logSlowShortcutMonitorLatencyIfNeeded(
                    event: event,
                    handledByShortcut: handledByShortcut,
                    elapsedMs: shortcutElapsedMs
                )
                let totalMs = (ProcessInfo.processInfo.systemUptime - phaseTotalStart) * 1000.0
                CmuxTypingTiming.logBreakdown(
                    path: "appMonitor.phase",
                    totalMs: totalMs,
                    event: event,
                    thresholdMs: 0.75,
                    parts: [
                        ("preludeMs", preludeMs),
                        ("shortcutMs", shortcutMs),
                    ],
                    extra: "handled=\(handledByShortcut ? 1 : 0)"
                )
#endif
                if handledByShortcut {
#if DEBUG
                    cmuxDebugLog("  → consumed by handleCustomShortcut")
#endif
                    return nil // Consume the event
                }
                return event // Pass through
            }
            self.handleBrowserOmnibarSelectionRepeatLifecycleEvent(event)
            if self.clearEscapeSuppressionForKeyUp(event: event, consumeIfSuppressed: true) {
                return nil
            }
            return event
        }
    }

    private func installShortcutDefaultsObserver() {
        guard shortcutDefaultsObserver == nil else { return }
        shortcutDefaultsObserver = NotificationCenter.default.addObserver(
            forName: KeyboardShortcutSettings.didChangeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleShortcutDefaultsDidChange()
            }
        }
    }

    private func handleShortcutDefaultsDidChange() {
        clearConfiguredShortcutChordState()
        scheduleReloadConfigurationMenuItemRefresh()
        scheduleSplitButtonTooltipRefreshAcrossWorkspaces()
    }

    private func currentConfiguredShortcutChordActions() -> [KeyboardShortcutSettings.Action] {
        KeyboardShortcutSettings.Action.allCases.filter { action in
            // Carbon owns the opt-in hotkey, while Global Search has a cached
            // foreground route before generic chord handling.
            guard !action.isSystemWideHotkey,
                  action != .globalSearch,
                  action.allowsChordShortcut else {
                return false
            }
            guard !action.isBrowserContentShortcut else { return false }
            return KeyboardShortcutSettings.shortcutBindings(for: action).contains { $0.shortcut.hasChord }
        }
    }

    func clearConfiguredShortcutChordState() {
        pendingConfiguredShortcutChord = nil
        activeConfiguredShortcutChordPrefixForCurrentEvent = nil
    }

    /// Coalesce shortcut-default changes and refresh on the next runloop turn to
    /// avoid mutating Bonsplit/SwiftUI-observed state during an active update pass.
    private func scheduleSplitButtonTooltipRefreshAcrossWorkspaces() {
        guard !splitButtonTooltipRefreshScheduled else { return }
        splitButtonTooltipRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.splitButtonTooltipRefreshScheduled = false
            self.refreshSplitButtonTooltipsAcrossWorkspaces()
        }
    }

    private func refreshSplitButtonTooltipsAcrossWorkspaces() {
        var refreshedManagers: Set<ObjectIdentifier> = []
        if let manager = tabManager {
            manager.refreshSplitButtonTooltips()
            refreshedManagers.insert(ObjectIdentifier(manager))
        }
        for context in mainWindowContexts.values {
            let manager = context.tabManager
            let identifier = ObjectIdentifier(manager)
            guard refreshedManagers.insert(identifier).inserted else { continue }
            manager.refreshSplitButtonTooltips()
        }
    }

    private func installGhosttyConfigObserver() {
        guard ghosttyConfigObserver == nil else { return }
        ghosttyConfigObserver = NotificationCenter.default.addObserver(
            forName: .ghosttyConfigDidReload,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshGhosttyGotoSplitShortcuts()
            Task { @MainActor [weak self] in
                self?.ghosttyConfigDidReloadForLiveReload()
            }
        }
    }

    /// Starts the Ghostty config file watcher and shows diagnostics from the
    /// launch-time config load, which ran before the reload observer existed.
    private func startGhosttyConfigLiveReload() {
        ghosttyConfigLiveReloadCoordinator.start()
        GhosttyApp.shared.configurationFilesWillLoad = { [weak self] in
            self?.ghosttyConfigLiveReloadCoordinator.noteConfigurationFilesWillLoad()
        }
        updateConfigurationDiagnosticsNotice()
    }

    private func ghosttyConfigDidReloadForLiveReload() {
        guard !isRunningUnderXCTestCached else { return }
        ghosttyConfigLiveReloadCoordinator.noteConfigurationDidReload()
        updateConfigurationDiagnosticsNotice()
    }

    @MainActor
    func cmuxConfigDiagnosticsDidReload(source: String, messages: [String]) {
        cmuxConfigDiagnosticMessages[source] = messages
        updateConfigurationDiagnosticsNotice()
    }

    @MainActor
    private func refreshCmuxConfigDiagnostics() {
        var messagesByStore: [String: [String]] = [:]
        for context in mainWindowContexts.values {
            guard let store = context.cmuxConfigStore else { continue }
            let messages = store.configurationIssues.compactMap { issue -> String? in
                guard let path = issue.sourcePath else { return nil }
                let location = issue.line.map { "\(path):\($0)" } ?? path
                return "\(location): \(issue.message ?? issue.settingName)"
            }
            messagesByStore[String(ObjectIdentifier(store).hashValue)] = messages
        }
        messagesByStore[CmuxSettingsFileStore.defaultPrimaryPath] =
            KeyboardShortcutSettings.settingsFileStore.configurationIssues
        cmuxConfigDiagnosticMessages = messagesByStore
        updateConfigurationDiagnosticsNotice()
    }

    @MainActor
    private func updateConfigurationDiagnosticsNotice() {
        var seen = Set<String>()
        let diagnosticMessages = (
            GhosttyApp.shared.lastLoadedConfigDiagnosticMessages
                + cmuxConfigDiagnosticMessages.values.flatMap { $0 }
        ).filter { seen.insert($0).inserted }
        ghosttyConfigDiagnosticsNoticePresenter.update(
            diagnosticMessages: diagnosticMessages
        )
    }

    private func installGlobalFontMagnificationObserver() {
        guard globalFontMagnificationObserver == nil else { return }
        globalFontMagnificationObserver = NotificationCenter.default.addObserver(
            forName: GlobalFontMagnification.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            GhosttyConfig.invalidateLoadCache()
            Task { @MainActor [weak self] in
                self?.reloadConfiguration(
                    source: "globalFontMagnificationDidChange",
                    reloadSettingsFromFile: false
                )
            }
        }
    }

    @objc func reloadConfigurationMenuItem(_ sender: Any?) {
        reloadConfiguration(source: "menu.reload_configuration")
    }

    func installReloadConfigurationMenuItemAction() {
        guard let appMenu = NSApp.mainMenu?.items.first?.submenu else { return }
        appMenu.delegate = self
        configureReloadConfigurationMenuItem(in: appMenu)
    }

    private func scheduleReloadConfigurationMenuItemRefresh() {
        guard !reloadConfigurationMenuItemRefreshScheduled else { return }
        reloadConfigurationMenuItemRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reloadConfigurationMenuItemRefreshScheduled = false
            self.installReloadConfigurationMenuItemAction()
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === NSApp.mainMenu?.items.first?.submenu else { return }
        configureReloadConfigurationMenuItem(in: menu)
    }

    private func configureReloadConfigurationMenuItem(in menu: NSMenu) {
        guard let item = reloadConfigurationMenuItem(in: menu) else { return }

        item.identifier = Self.reloadConfigurationMenuItemIdentifier
        item.target = self
        item.action = #selector(reloadConfigurationMenuItem(_:))

        let shortcut = KeyboardShortcutSettings.menuShortcut(for: .reloadConfiguration)
        if let keyEquivalent = shortcut.menuItemKeyEquivalent {
            item.keyEquivalent = keyEquivalent
            item.keyEquivalentModifierMask = shortcut.modifierFlags
        } else {
            item.keyEquivalent = ""
            item.keyEquivalentModifierMask = []
        }
    }

    private func reloadConfigurationMenuItem(in menu: NSMenu) -> NSMenuItem? {
        if let identifiedItem = menu.items.first(where: { $0.identifier == Self.reloadConfigurationMenuItemIdentifier }) {
            return identifiedItem
        }

        let reloadConfigurationTitle = String(
            localized: "menu.app.reloadConfiguration",
            defaultValue: "Reload Configuration"
        )
        return menu.items.first(where: { $0.title == reloadConfigurationTitle })
    }

    @discardableResult
    func reloadConfiguration(
        soft: Bool = false,
        source: String,
        reloadSettingsFromFile: Bool = true,
        preferredColorScheme: GhosttyConfig.ColorSchemePreference? = nil,
        completion:
            GhosttyApp.ConfigurationReloadCompletion? = nil,
        commitCompletion:
            GhosttyApp.ConfigurationReloadCommitCompletion? = nil
    ) -> Bool {
#if DEBUG
        cmuxDebugLog("reload.config.request source=\(source) soft=\(soft)")
#endif
        return GhosttyApp.shared.reloadConfiguration(
            soft: soft,
            source: source,
            reloadSettingsFromFile: reloadSettingsFromFile,
            preferredColorScheme: preferredColorScheme,
            completion: completion,
            commitCompletion: commitCompletion
        )
    }

    @MainActor
    func reloadCmuxConfigStores(source: String) {
        configStoreReloadCoordinator.reload(source: source)
        reconcileSocketListenerConfiguration(source: source)
        refreshCmuxConfigDiagnostics()
    }

    var reloadableConfigStores: [any CmuxConfigStoreReloading] {
        mainWindowContexts.values.compactMap { $0.cmuxConfigStore }
    }

    func refreshWindowTitlesAfterConfigReload() {
        refreshWindowTitlesAcrossMainWindows()
    }

    private func refreshGhosttyGotoSplitShortcuts() {
        ghosttyGotoSplitLeftShortcut = GhosttyApp.shared.storedShortcut(
            forBindingAction: "goto_split:left"
        )
        ghosttyGotoSplitRightShortcut = GhosttyApp.shared.storedShortcut(
            forBindingAction: "goto_split:right"
        )
        ghosttyGotoSplitUpShortcut = GhosttyApp.shared.storedShortcut(
            forBindingAction: "goto_split:up"
        )
        ghosttyGotoSplitDownShortcut = GhosttyApp.shared.storedShortcut(
            forBindingAction: "goto_split:down"
        )
        ghosttyGotoSplitPreviousShortcut = GhosttyApp.shared.storedShortcut(
            forBindingAction: "goto_split:previous"
        )
        ghosttyGotoSplitNextShortcut = GhosttyApp.shared.storedShortcut(
            forBindingAction: "goto_split:next"
        )
    }

    private func handleQuitShortcutWarning(
        onCancel: (() -> Void)? = nil
    ) -> Bool {
        if let activeQuitConfirmationAlertPresenter {
            if let onCancel {
                activeQuitConfirmationAlertPresenter.joinCancellationAction(onCancel)
            }
            return true
        }
        let buildFlavor = BuildFlavor.current
        let quitConfirmationStore = QuitConfirmationStore(defaults: .standard)
        let confirmQuitMode = quitConfirmationStore.confirmQuitMode
        let shouldEvaluateDirtyWorkspaces = Self.shouldEvaluateQuitConfirmationDirtyWorkspaces(
            isQuitWarningConfirmed: false,
            buildFlavor: buildFlavor,
            confirmQuitMode: confirmQuitMode
        )
        let hasDirtyWorkspaces = shouldEvaluateDirtyWorkspaces
            ? hasQuitConfirmationDirtyWorkspaces()
            : false
        if !quitConfirmationStore.shouldShowConfirmation(
            isQuitWarningConfirmed: false,
            hasDirtyWorkspaces: hasDirtyWorkspaces,
            isDevBuild: buildFlavor == .dev
        ) {
            Self.requestApplicationTermination()
            return true
        }

        presentQuitConfirmationAlert(ownsTerminateRequest: false) { [weak self] response, suppressionState in
            if suppressionState == .on {
                QuitConfirmationStore(defaults: .standard).setEnabled(false)
            }

            if response == .alertFirstButtonReturn {
                // Mark as confirmed so applicationShouldTerminate does not show a
                // second alert when NSApp.terminate re-enters the delegate callback.
                self?.isQuitWarningConfirmed = true
                AppDelegate.requestApplicationTermination()
            } else {
                onCancel?()
            }
        }
        return true
    }

    /// Dispatches configured shortcuts using the event window’s focus and chord state.
    private func handleCustomShortcut(event: NSEvent) -> Bool {
        guard event.type == .keyDown else {
            clearConfiguredShortcutChordState()
            return false
        }
        // A recorder being armed must suppress every app-level shortcut so the
        // keystroke reaches it to be rebound. The legacy in-app recorder signals
        // this via `KeyboardShortcutRecorderActivity`; the live Settings UI uses
        // the `CmuxSettingsUI` package recorder, which publishes its own armed
        // flag (it cannot reach the app-target activity type). Honor both — or
        // the numbered ⌃/⌘1–9 handler below silently eats keystrokes mid-record
        // and the recorder never captures (issue #5189).
        guard !KeyboardShortcutRecorderActivity.isAnyRecorderActive,
              !RecorderHostButton.isActivelyRecording else {
            clearConfiguredShortcutChordState()
            return false
        }

        if shortcutRoutingShouldBypassForPrintableOptionText(event: event) {
            let shortcutWindow = resolvedShortcutEventWindow(event) ?? shortcutRoutingActiveWindow
            if shortcutResponderHasMarkedText(shortcutWindow?.firstResponder) {
                clearConfiguredShortcutChordState()
                return false
            }
        }

        // `charactersIgnoringModifiers` can be nil for some synthetic NSEvents and certain special keys.
        // Treat nil as "" and rely on keyCode/layout-aware fallback logic where needed.
        // When a non-Latin input source is active (Korean, Chinese, Japanese, etc.),
        // charactersIgnoringModifiers returns non-ASCII characters that never match
        // Latin shortcut keys. Normalize via KeyboardLayout so downstream comparisons
        // (Cmd+1-9, Ctrl+1-9, omnibar N/P, command palette, etc.) work correctly.
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if let pendingConfiguredShortcutChord,
           pendingConfiguredShortcutChord.windowNumber == configuredShortcutChordWindowNumber(for: event) {
            activeConfiguredShortcutChordPrefixForCurrentEvent = pendingConfiguredShortcutChord.firstStroke
        } else {
            activeConfiguredShortcutChordPrefixForCurrentEvent = nil
        }
        pendingConfiguredShortcutChord = nil
        defer { activeConfiguredShortcutChordPrefixForCurrentEvent = nil; clearShortcutEventFocusContextCache(for: event) }

        // While hint labels show, every key belongs to hint mode first.
        if WindowHintController.shared.isActive {
            if matchConfiguredShortcut(event: event, action: .showWindowHints) {
                WindowHintController.shared.cancel()
                return true
            }
            if WindowHintController.shared.interceptKeyDown(event, in: resolvedShortcutEventWindow(event) ?? NSApp.keyWindow) {
                return true
            }
        }

        if let textBoxShortcutTabManager = terminalTextShortcutBypassTabManagerBeforeContextResolution(
            event: event,
            normalizedFlags: flags.subtracting([.numericPad, .function, .capsLock])
        ) {
            textBoxShortcutTabManager.clearFocusedTerminalTextBoxHideEscapeArm()
            return false
        }

        let chars = KeyboardLayout.normalizedCharacters(for: event)
        let hasControl = flags.contains(.control)
        let hasCommand = flags.contains(.command)
        let hasOption = flags.contains(.option)
        let isControlOnly = hasControl && !hasCommand && !hasOption
        let controlDChar = chars == "d" || event.characters == "\u{04}"
        let isControlD = isControlOnly && (controlDChar || event.keyCode == 2)
#if DEBUG
        if isControlD {
            writeChildExitKeyboardProbe(
                [
                    "probeAppShortcutCharsHex": childExitKeyboardProbeHex(event.characters),
                    "probeAppShortcutCharsIgnoringHex": childExitKeyboardProbeHex(event.charactersIgnoringModifiers),
                    "probeAppShortcutKeyCode": String(event.keyCode),
                    "probeAppShortcutModsRaw": String(event.modifierFlags.rawValue),
                ],
                increments: ["probeAppShortcutCtrlDSeenCount": 1]
            )
        }
#endif

        // Don't steal shortcuts from close-confirmation alerts. Keep standard alert key
        // equivalents working and avoid surprising actions while the confirmation is up.
        let closeConfirmationTitles = [
            String(localized: "dialog.closeWorkspace.title", defaultValue: "Close workspace?"),
            String(localized: "dialog.closeWorkspaces.title", defaultValue: "Close workspaces?"),
            String(localized: "dialog.closeTab.title", defaultValue: "Close tab?"),
            String(localized: "dialog.closeOtherTabs.title", defaultValue: "Close other tabs?"),
            String(localized: "dialog.closePane.title", defaultValue: "Close pane?"),
            String(localized: "dialog.closeWindow.title", defaultValue: "Close window?"),
        ]
        let closeConfirmationPanel = NSApp.windows
            .compactMap { $0 as? NSPanel }
            .first { panel in
                guard panel.isVisible, let root = panel.contentView else { return false }
                return closeConfirmationTitles.contains { title in
                    findStaticText(in: root, equals: title)
                }
            }
        if let closeConfirmationPanel {
            // Special-case: Cmd+D should confirm destructive close on alerts.
            // XCUITest key events often hit the app-level local monitor first, so forward the key
            // equivalent to the alert panel explicitly.
            if matchShortcut(
                event: event,
                shortcut: StoredShortcut(key: "d", command: true, shift: false, option: false, control: false)
            ),
               let root = closeConfirmationPanel.contentView,
               let closeButton = findButton(
                   in: root,
                   titled: String(localized: "common.close", defaultValue: "Close")
               ) {
                closeButton.performClick(nil)
                return true
            }
            return false
        }

        if NSApp.modalWindow != nil || shortcutRoutingKeyWindow?.attachedSheet != nil {
            return false
        }

        if browserFocusModePanelForShortcutEvent(event) != nil {
#if DEBUG
            cmuxDebugLog("browser.focusMode.shortcutMonitor.bypass \(debugShortcutRouteSnapshot(event: event))")
#endif
            return false
        }

        let normalizedFlags = flags.subtracting([.numericPad, .function, .capsLock])
        let commandPaletteTargetWindow = commandPaletteWindowForShortcutEvent(event)
        let isPlainEscape = normalizedFlags.isEmpty && event.keyCode == 53
        if !isPlainEscape {
            let textBoxShortcutTabManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            textBoxShortcutTabManager?.clearFocusedTerminalTextBoxHideEscapeArm()
        }
        let commandPaletteShortcutWindow = shouldHandleCommandPaletteShortcutEvent(
            event,
            paletteWindow: commandPaletteTargetWindow
        ) ? commandPaletteTargetWindow : nil
        let commandPaletteVisibleInTargetWindow = commandPaletteShortcutWindow.map {
            isCommandPaletteVisible(for: $0)
        } ?? false
        let commandPalettePendingOpenInTargetWindow = commandPaletteTargetWindow.map {
            isCommandPalettePendingOpen(for: $0)
        } ?? false
        let commandPaletteOverlayVisibleInTargetWindow = commandPaletteTargetWindow.map {
            isCommandPaletteOverlayPresented(in: $0)
        } ?? false
        let commandPaletteResponderActiveInTargetWindow = commandPaletteTargetWindow.map {
            isCommandPaletteResponderActive(in: $0)
        } ?? false
        let commandPaletteInteractiveInTargetWindow =
            commandPaletteVisibleInTargetWindow
            || commandPaletteOverlayVisibleInTargetWindow
            || commandPaletteResponderActiveInTargetWindow
        let commandPaletteEffectiveInTargetWindow =
            commandPaletteInteractiveInTargetWindow
            || commandPalettePendingOpenInTargetWindow

#if DEBUG
        if event.keyCode == 36 || event.keyCode == 76 {
            cmuxDebugLog(
                "shortcut.return.raw " +
                "interactive=\(commandPaletteInteractiveInTargetWindow ? 1 : 0) " +
                "effective=\(commandPaletteEffectiveInTargetWindow ? 1 : 0) " +
                "target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                "shortcutWindow={\(debugWindowToken(commandPaletteShortcutWindow))} " +
                "responderTarget=\(commandPaletteResponderActiveInTargetWindow ? 1 : 0) " +
                "overlayTarget=\(commandPaletteOverlayVisibleInTargetWindow ? 1 : 0) " +
                "pendingTarget=\(commandPalettePendingOpenInTargetWindow ? 1 : 0) " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
        }
#endif

        if isPlainEscape {
            let activePaletteWindow = activeCommandPaletteWindow()
            let escapePaletteWindow: NSWindow? = {
                if let targetWindow = commandPaletteTargetWindow {
                    guard commandPaletteEffectiveInTargetWindow else {
                        return nil
                    }
                    return targetWindow
                }
                return activePaletteWindow
            }()
#if DEBUG
            cmuxDebugLog(
                "shortcut.escape route target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                "active={\(debugWindowToken(activePaletteWindow))} " +
                "visibleTarget=\(commandPaletteVisibleInTargetWindow ? 1 : 0) " +
                "pendingTarget=\(commandPalettePendingOpenInTargetWindow ? 1 : 0) " +
                "overlayTarget=\(commandPaletteOverlayVisibleInTargetWindow ? 1 : 0) " +
                "responderTarget=\(commandPaletteResponderActiveInTargetWindow ? 1 : 0) " +
                "effectiveTarget=\(commandPaletteEffectiveInTargetWindow ? 1 : 0) " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
            if commandPaletteTargetWindow != nil,
               !commandPaletteVisibleInTargetWindow,
               !commandPalettePendingOpenInTargetWindow,
               (commandPaletteOverlayVisibleInTargetWindow || commandPaletteResponderActiveInTargetWindow) {
                cmuxDebugLog(
                    "shortcut.escape stateMismatch target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                    "overlayTarget=\(commandPaletteOverlayVisibleInTargetWindow ? 1 : 0) " +
                    "responderTarget=\(commandPaletteResponderActiveInTargetWindow ? 1 : 0)"
                )
            }
#endif
            if let paletteWindow = escapePaletteWindow,
               isCommandPaletteEffectivelyVisible(in: paletteWindow) {
                if commandPaletteMarkedTextInput(in: paletteWindow) != nil {
#if DEBUG
                    cmuxDebugLog(
                        "shortcut.escape imeMarkedTextBypass consumed=0 target={\(debugWindowToken(paletteWindow))}"
                    )
#endif
                    return false
                }
                clearCommandPalettePendingOpen(for: paletteWindow)
                beginCommandPaletteEscapeSuppression(for: paletteWindow)
                NotificationCenter.default.post(name: .commandPaletteDismissRequested, object: paletteWindow)
#if DEBUG
                cmuxDebugLog("shortcut.escape paletteDismiss consumed=1 target={\(debugWindowToken(paletteWindow))}")
#endif
                return true
            }
            let suppressionWindow = commandPaletteTargetWindow
                ?? event.window
                ?? shortcutRoutingActiveWindow
            if shouldConsumeSuppressedEscape(event: event, window: suppressionWindow) {
#if DEBUG
                cmuxDebugLog(
                    "shortcut.escape suppressionConsume consumed=1 target={\(debugWindowToken(suppressionWindow))} " +
                    "repeat=\(event.isARepeat ? 1 : 0)"
                )
#endif
                return true
            }
            if let requestAge = recentCommandPaletteRequestAge(for: suppressionWindow) {
                beginCommandPaletteEscapeSuppression(for: suppressionWindow)
#if DEBUG
                cmuxDebugLog(
                    "shortcut.escape requestGraceConsume consumed=1 target={\(debugWindowToken(suppressionWindow))} " +
                    "ageMs=\(Int(requestAge * 1000)) repeat=\(event.isARepeat ? 1 : 0)"
                )
#endif
                return true
            }
#if DEBUG
            cmuxDebugLog(
                "shortcut.escape paletteDismiss consumed=0 target={\(debugWindowToken(commandPaletteTargetWindow))} " +
                "active={\(debugWindowToken(activePaletteWindow))}"
            )
#endif
        }

        let paletteUsesInlineTextHandling = commandPaletteShortcutWindow.map { isCommandPaletteMultilineTextResponderActive(in: $0) } ?? false
        let isAgentInboxReplyFieldFocused = commandPaletteShortcutWindow.map {
            agentInboxReplyFieldWindow === $0
        } ?? false

        let paletteSelectionDelta = contextAwareCommandPaletteSelectionDelta(for: event)

        if shouldRouteCommandPaletteSelectionNavigation(
            delta: paletteSelectionDelta,
            isInteractive: commandPaletteInteractiveInTargetWindow,
            usesInlineTextHandling: paletteUsesInlineTextHandling,
            isAgentInboxReplyFieldFocused: isAgentInboxReplyFieldFocused
        ),
           let delta = paletteSelectionDelta,
           let paletteWindow = commandPaletteShortcutWindow {
            NotificationCenter.default.post(name: .commandPaletteMoveSelection, object: paletteWindow, userInfo: ["delta": delta])
            return true
        }

        let shouldRouteConfiguredPaletteSelection = commandPaletteShortcutWindow != nil && shouldRouteCommandPaletteSelectionNavigation(
            delta: 1,
            isInteractive: commandPaletteInteractiveInTargetWindow,
            usesInlineTextHandling: paletteUsesInlineTextHandling,
            isAgentInboxReplyFieldFocused: isAgentInboxReplyFieldFocused
        )

        if shouldRouteConfiguredPaletteSelection, let paletteWindow = commandPaletteShortcutWindow {
            for (action, delta) in [(KeyboardShortcutSettings.Action.commandPaletteNext, 1), (.commandPalettePrevious, -1)] {
                guard KeyboardShortcutSettings.shortcutBindings(for: action).contains(where: { $0.shortcut.hasChord }),
                      matchConfiguredShortcut(event: event, action: action) else { continue }
                NotificationCenter.default.post(name: .commandPaletteMoveSelection, object: paletteWindow, userInfo: ["delta": delta])
                return true
            }
        }

        if commandPaletteInteractiveInTargetWindow,
           let paletteWindow = commandPaletteShortcutWindow {
            let paletteFieldEditorHasMarkedText = commandPaletteFieldEditorHasMarkedText(in: paletteWindow)
            let paletteSnapshot = mainWindowId(for: paletteWindow).map(commandPaletteSnapshot(windowId:)) ?? .empty
            let paletteUsesInlineReturnHandling = paletteUsesInlineTextHandling
            if isPlainEscape {
                if paletteFieldEditorHasMarkedText {
                    return false
                }
                NotificationCenter.default.post(name: .commandPaletteDismissRequested, object: paletteWindow)
                return true
            }

            let shouldSubmitPalette = shouldSubmitCommandPaletteWithReturn(
                keyCode: event.keyCode,
                flags: event.modifierFlags,
                mode: paletteSnapshot.mode
            )
#if DEBUG
            if event.keyCode == 36 || event.keyCode == 76 {
                cmuxDebugLog(
                    "shortcut.palette.return target={\(debugWindowToken(paletteWindow))} " +
                    "mode=\(paletteSnapshot.mode) " +
                    "inline=\(paletteUsesInlineReturnHandling ? 1 : 0) " +
                    "submit=\(shouldSubmitPalette ? 1 : 0) " +
                    "marked=\(paletteFieldEditorHasMarkedText ? 1 : 0) " +
                    "\(debugShortcutRouteSnapshot(event: event))"
                )
            }
#endif
            if paletteUsesInlineReturnHandling,
               event.keyCode == 36 || event.keyCode == 76 {
                return false
            }
            if shouldSubmitPalette {
                if paletteFieldEditorHasMarkedText {
                    return false
                }
                NotificationCenter.default.post(name: .commandPaletteSubmitRequested, object: paletteWindow)
                return true
            }
        }

        // Guard against stale browserAddressBarFocusedPanelId after focus transitions
        // (e.g., split that doesn't properly blur the address bar). If the first responder
        // is a terminal surface, the address bar can't be focused.
        if browserAddressBarFocusedPanelId != nil,
           (shortcutRoutingKeyWindow?.firstResponder).cmuxStrictOwningGhosttyView() != nil {
#if DEBUG
            let stalePanelToken = browserAddressBarFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            let firstResponderType = shortcutRoutingKeyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            cmuxDebugLog(
                "browser.focus.addressBar.staleClear panel=\(stalePanelToken) " +
                "reason=terminal_first_responder fr=\(firstResponderType)"
            )
#endif
            browserAddressBarFocusedPanelId = nil
            stopBrowserOmnibarSelectionRepeat()
        }

        let focusedAddressBarPanelIdInShortcutContext = focusedBrowserAddressBarPanelIdForShortcutEvent(event)
        let hasFocusedAddressBarInShortcutContext = focusedAddressBarPanelIdInShortcutContext != nil

        if shouldRouteConfiguredPaletteSelection, activeConfiguredShortcutChordPrefixForCurrentEvent == nil, armConfiguredShortcutChordIfNeeded(event: event, actions: [.commandPaletteNext, .commandPalettePrevious]) {
            return true
        }

        if CmuxFeatureFlags.shared.isAgentInboxQuickViewEnabled,
           matchConfiguredShortcut(event: event, action: .agentInbox) {
            let targetWindow = commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
            requestAgentInbox(preferredWindow: targetWindow, source: "shortcut.agentInbox")
            return true
        }

        // Open Chief: toggles Home, so the same keys return to the workspace.
        // When chief.enabled is off the shortcut is not consumed, so the
        // keystroke still reaches the focused surface.
        if matchConfiguredShortcut(event: event, action: .openChief),
           openChiefHome(
               preferredWindow: preferredMainWindowContextForShortcutRouting(event: event)?.window,
               toggle: true,
               source: "shortcut.openChief"
           ) {
            return true
        }

        if commandPaletteEffectiveInTargetWindow {
            if matchConfiguredShortcut(event: event, action: .commandPalette) {
                let targetWindow = commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
                requestCommandPaletteCommands(preferredWindow: targetWindow, source: "shortcut.commandPalette")
                return true
            }

            if !hasFocusedAddressBarInShortcutContext,
               matchConfiguredShortcut(event: event, action: .goToWorkspace) {
                let targetWindow = commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
                requestCommandPaletteSwitcher(preferredWindow: targetWindow, source: "shortcut.goToWorkspace")
                return true
            }

            if activeConfiguredShortcutChordPrefixForCurrentEvent == nil,
               armConfiguredShortcutChordIfNeeded(event: event, actions: [.commandPalette]) {
                return true
            }

            if activeConfiguredShortcutChordPrefixForCurrentEvent == nil,
               !hasFocusedAddressBarInShortcutContext,
               armConfiguredShortcutChordIfNeeded(event: event, actions: [.goToWorkspace]) {
                return true
            }
        }

        // Active marked text owns every non-Command event, regardless of which
        // NSTextInputClient has focus. Command shortcuts remain available while
        // composing because Command is not part of IME input sequences.
        let shortcutWindowForMarkedText = resolvedShortcutEventWindow(event)
            ?? event.window
            ?? shortcutRoutingActiveWindow
            ?? shortcutRoutingKeyWindow
        let shortcutResponderForMarkedText = shortcutWindowForMarkedText?.firstResponder
        if !normalizedFlags.contains(.command) {
            if let ghosttyView = shortcutResponderForMarkedText.cmuxStrictOwningGhosttyView(),
               ghosttyView.hasMarkedText() {
                return false
            }
            if shortcutResponderHasMarkedText(shortcutResponderForMarkedText) {
                return false
            }
        }

        let globalSearchShortcuts = globalSearchShortcutsForRouting().map(\.shortcut)
        let matchesGlobalSearchShortcut = matchGlobalSearchShortcut(
            event: event,
            normalizedFlags: normalizedFlags
        )
        let commandPaletteConsumesShortcut = shouldConsumeShortcutWhileCommandPaletteVisible(
            isCommandPaletteVisible: commandPaletteEffectiveInTargetWindow,
            normalizedFlags: normalizedFlags, chars: chars, keyCode: event.keyCode
        )
        let commandPaletteCanRouteUnarmedGlobalSearch = commandPaletteEffectiveInTargetWindow && commandPaletteConsumesShortcut
        let globalSearchUnarmedChordPrefixMatches = matchesUnarmedGlobalSearchChordPrefix(event, normalizedFlags: normalizedFlags)
        switch routeVisibleGlobalSearchShortcut(event, normalizedFlags: normalizedFlags) {
        case .handled:
            return true
        case .queryOwnsEvent:
            return false
        case .notApplicable:
            break
        }
        if matchesGlobalSearchShortcut,
           activeConfiguredShortcutChordPrefixForCurrentEvent != nil
            || commandPaletteCanRouteUnarmedGlobalSearch {
            toggleGlobalSearchPalette()
            return true
        }
        if globalSearchUnarmedChordPrefixMatches,
           commandPaletteCanRouteUnarmedGlobalSearch {
            if globalSearchShortcutWhenClauseAllows(event: event),
               armConfiguredShortcutChordIfNeeded(event: event, actions: [], shortcuts: globalSearchShortcuts) { return true }
        }
        if commandPaletteConsumesShortcut { return true }
        if commandPaletteEffectiveInTargetWindow,
           activeConfiguredShortcutChordPrefixForCurrentEvent == nil { return false }

        if isPlainEscape {
            let escapeWindow = resolvedShortcutEventWindow(event) ?? shortcutRoutingActiveWindow
            let textBoxShortcutTabManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            if let escapeWindow,
               isMainTerminalWindow(escapeWindow) {
                if textBoxShortcutTabManager?.consumeFocusedTerminalTextBoxHideEscapeIfArmed(in: escapeWindow) == true {
                    return true
                }
            } else {
                textBoxShortcutTabManager?.clearFocusedTerminalTextBoxHideEscapeArm()
            }
            if escapeWindow?.firstResponder is TextBoxInputTextView {
                return false
            }
        }

        // When the notifications popover is open, Escape should dismiss it immediately.
        if flags.isEmpty, event.keyCode == 53, titlebarAccessoryController.dismissNotificationsPopoverIfShown() {
            return true
        }

        // When the notifications popover is showing an empty state, consume plain typing
        // so key presses do not leak through into the focused terminal.
        if flags.isDisjoint(with: [.command, .control, .option]),
           titlebarAccessoryController.isNotificationsPopoverShown(),
           (notificationStore?.notifications.isEmpty ?? false) {
            return true
        }

        let canvasSurfaceDigitShortcutIsActive =
            shortcutEventFocusContext(event).shortcutContext.bool(ShortcutContextKnownKey.workspaceCanvasLayout.rawValue) &&
            shortcutWhenClauseAllows(action: .selectSurfaceByNumber, event: event) &&
            numberedConfiguredShortcutDigit(event: event, action: .selectSurfaceByNumber) != nil

        if !canvasSurfaceDigitShortcutIsActive,
           let mode = rightSidebarModeShortcut(for: event),
           let rightSidebarWindow = mainWindowForShortcutEvent(event) ?? event.window ?? shortcutRoutingActiveWindow,
           shouldRouteRightSidebarModeShortcut(in: rightSidebarWindow) {
            _ = focusRightSidebarInActiveMainWindow(
                mode: mode,
                focusFirstItem: true,
                preferredWindow: rightSidebarWindow
            )
            return true
        }

        let hasEventWindowContext = shortcutEventHasAddressableWindow(event)
        let didSynchronizeShortcutContext = synchronizeShortcutRoutingContext(event: event)
        let eventWindowMayRouteAuxiliaryShortcut = cmuxWindowShouldOwnCloseShortcut(
            resolvedShortcutEventWindow(event)
        )
        if hasEventWindowContext && !didSynchronizeShortcutContext && !eventWindowMayRouteAuxiliaryShortcut {
            if handleDetachedInspectorCloseShortcutOutsideMainContext(event: event) {
                return true
            }
#if DEBUG
            cmuxDebugLog("handleCustomShortcut: unresolved event window context; bypassing app shortcut handling")
#endif
            return false
        }
        if handleFocusedFileExplorerOpenSelectionShortcut(
            event,
            preferredWindow: mainWindowForShortcutEvent(event) ?? resolvedShortcutEventWindow(event) ?? shortcutRoutingActiveWindow
        ) {
            return true
        }
        if cmuxCloseFocusedTerminalFindForEscape(event: event, appDelegate: self) { return true }
        if handleSimulatorShortcutRouting(event) { return true }
        if matchConfiguredShortcut(event: event, action: .find) {
            if performFocusedDockShortcut(
                .startFind,
                action: .find,
                event: event
            ) {
                return true
            }
            let shortcutWindow = resolvedShortcutEventWindow(event)
            cmuxRememberFindSelectionBeforePanelFocusMove(tabManager: tabManager, window: shortcutWindow ?? shortcutRoutingKeyWindow); return performFindShortcutInActiveMainWindow(preferredWindow: shortcutWindow)
        }

        // Keep keyboard routing deterministic after split close/reparent transitions:
        // before processing shortcuts, converge first responder with the focused terminal panel.
        if isControlD {
#if DEBUG
            let selected = tabManager?.selectedTabId?.uuidString.prefix(5) ?? "nil"
            let focused = tabManager?.selectedWorkspace?.focusedPanelId?.uuidString.prefix(5) ?? "nil"
            let frType = shortcutRoutingKeyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            cmuxDebugLog("shortcut.ctrlD stage=preReconcile selected=\(selected) focused=\(focused) fr=\(frType)")
#endif
            tabManager?.reconcileFocusedPanelFromFirstResponderForKeyboard()
            #if DEBUG
            let frAfterType = shortcutRoutingKeyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            cmuxDebugLog("shortcut.ctrlD stage=postReconcile fr=\(frAfterType)")
            writeChildExitKeyboardProbe([:], increments: ["probeAppShortcutCtrlDPassedCount": 1])
            #endif
            // Ctrl+D belongs to the focused terminal surface; never treat it as an app shortcut.
            return false
        }
        // Chrome-like omnibar navigation while holding Ctrl+N / Ctrl+P.
        if let delta = controlOmnibarSelectionDelta(
            hasFocusedAddressBar: hasFocusedAddressBarInShortcutContext,
            flags: flags,
            chars: chars
        ),
           let focusedAddressBarPanelIdInShortcutContext {
            dispatchBrowserOmnibarSelectionMove(panelId: focusedAddressBarPanelIdInShortcutContext, delta: delta)
            startBrowserOmnibarSelectionRepeatIfNeeded(
                panelId: focusedAddressBarPanelIdInShortcutContext,
                keyCode: event.keyCode,
                delta: delta
            )
            return true
        }

        if let delta = browserOmnibarSelectionDeltaForArrowNavigation(
            hasFocusedAddressBar: hasFocusedAddressBarInShortcutContext,
            flags: event.modifierFlags,
            keyCode: event.keyCode
        ),
           let focusedAddressBarPanelIdInShortcutContext {
            dispatchBrowserOmnibarSelectionMove(panelId: focusedAddressBarPanelIdInShortcutContext, delta: delta)
            return true
        }

        // Fast path for normal typing and terminal navigation keys (for example Up-arrow
        // history): after command-palette/notification handling and browser omnibar
        // arrow navigation above, most plain key events have no app-level shortcut behavior.
        if shouldBypassPlainKeyShortcutRouting(event: event, normalizedFlags: normalizedFlags) {
            return false
        }

        if activeConfiguredShortcutChordPrefixForCurrentEvent == nil {
            let availableChordActions = currentConfiguredShortcutChordActions().filter { action in
                // Arm by the effective `when` clause (its shortcuts.when override or
                // the built-in context default), matching the keyDown gate, so a
                // `when`-broadened chord arms in its allowed context and a narrowed
                // one does not swallow its first stroke elsewhere (issue #5189).
                shortcutWhenClauseAllows(action: action, event: event)
            }
            if armConfiguredShortcutChordIfNeeded(event: event, actions: availableChordActions) {
                return true
            }
        }

        let configuredCmuxShortcutContext = preferredMainWindowContextForShortcutRouting(event: event)
        let configuredCmuxShortcutActions = configuredCmuxShortcutActions(for: configuredCmuxShortcutContext)

        if activeConfiguredShortcutChordPrefixForCurrentEvent == nil,
           armConfiguredShortcutChordIfNeeded(
               event: event,
               actions: [],
               shortcuts: configuredCmuxShortcutActions.compactMap(\.shortcut)
           ) {
            return true
        }

        // Focused browser web content owns document-editing command equivalents
        // (copy/cut/select-all/italic). Yield them so e.g. Cmd+I italicizes in web
        // writing apps (Notion, Google Docs, …) instead of opening Show
        // Notifications. This special-cases only the editing collision: the action
        // stays generally available, so non-colliding custom bindings (e.g.
        // Cmd+Shift+I) still open notifications from a browser pane. Gated to the
        // actual web view owning first responder — not just the browser being the
        // selected pane — so Cmd+I keeps working when the sidebar, address bar, or
        // other chrome holds focus, and to the no-active-chord case so a configured
        // chord whose second stroke is Cmd+I/C/X/A still completes (issue #6776).
        if activeConfiguredShortcutChordPrefixForCurrentEvent == nil,
           shouldRouteBrowserDocumentEditingCommandEquivalentThroughWebContentFirst(event),
           shortcutEventFirstResponderOwnsBrowserWebView(event) {
            return false
        }

        if !hasFocusedAddressBarInShortcutContext,
           shouldRouteInlineVSCodeCommandPaletteShortcutThroughWebContentFirst(
               event,
               pageURL: shortcutEventBrowserPanel(event)?.webView.url
           ) {
            return false
        }
        if activeConfiguredShortcutChordPrefixForCurrentEvent == nil,
           globalSearchShortcuts.contains(where: \.hasChord),
           globalSearchShortcutWhenClauseAllows(event: event),
           armConfiguredShortcutChordIfNeeded(event: event, actions: [], shortcuts: globalSearchShortcuts) {
            return true
        }
        if matchesGlobalSearchShortcut {
            toggleGlobalSearchPalette()
            return true
        }
        if matchConfiguredShortcut(event: event, action: .commandPalette) {
            let targetWindow = commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
            requestCommandPaletteCommands(preferredWindow: targetWindow, source: "shortcut.commandPalette")
            return true
        }
        if handleSavedLayoutShortcut(event) { return true }

        if !hasFocusedAddressBarInShortcutContext,
           matchConfiguredShortcut(event: event, action: .goToWorkspace) {
            let targetWindow = commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
            requestCommandPaletteSwitcher(preferredWindow: targetWindow, source: "shortcut.goToWorkspace")
            return true
        }

        if matchConfiguredShortcut(event: event, action: .quit) {
            return handleQuitShortcutWarning()
        }
        if matchConfiguredShortcut(event: event, action: .openSettings) {
            openPreferencesWindow(debugSource: "shortcut.openSettings")
            return true
        }
        if handleCloudTeamPickerShortcut(event) { return true }
        if matchConfiguredShortcut(event: event, action: .reloadConfiguration) {
            reloadConfiguration(source: "shortcut.reloadConfiguration")
            return true
        }

        if matchConfiguredShortcut(event: event, action: .toggleFullScreen) {
            guard let targetWindow = mainWindowForShortcutEvent(event) else {
                return false
            }
            targetWindow.toggleFullScreen(nil)
            return true
        }

        if handleConfiguredCmuxShortcut(
            event: event,
            actions: configuredCmuxShortcutActions,
            context: configuredCmuxShortcutContext
        ) {
            return true
        }

        // Primary UI shortcuts
        if matchConfiguredShortcut(event: event, action: .toggleSidebar) {
            _ = toggleSidebarInActiveMainWindow(preferredWindow: mainWindowForShortcutEvent(event))
            return true
        }

        if matchConfiguredShortcut(event: event, action: .focusSidebar) {
            _ = focusSidebarForKeyboard(preferredWindow: mainWindowForShortcutEvent(event))
            return true
        }

        if CmuxFeatureFlags.shared.isWindowHintsEnabled,
           matchConfiguredShortcut(event: event, action: .showWindowHints),
           let window = mainWindowForShortcutEvent(event) {
            _ = WindowHintController.shared.toggle(in: window)
            return true
        }

        if matchConfiguredShortcut(event: event, action: .newTab) {
#if DEBUG
            cmuxDebugLog("shortcut.action name=newWorkspace \(debugShortcutRouteSnapshot(event: event))")
#endif
            performNewWorkspaceAction(
                event: event,
                debugSource: "shortcut.cmdN",
                localOnly: true
            )
            return true
        }

        if matchConfiguredShortcut(event: event, action: .newBrowserWorkspace) {
#if DEBUG
            cmuxDebugLog("shortcut.action name=newBrowserWorkspace \(debugShortcutRouteSnapshot(event: event))")
#endif
            performNewBrowserWorkspaceAction(event: event, debugSource: "shortcut.optCmdN")
            return true
        }

        if matchConfiguredShortcut(event: event, action: .newLocalWorkspace) {
#if DEBUG
            cmuxDebugLog("shortcut.action name=newLocalWorkspace \(debugShortcutRouteSnapshot(event: event))")
#endif
            performNewLocalWorkspaceAction(event: event, debugSource: "shortcut.ctrlOptCmdN")
            return true
        }

        if matchConfiguredShortcut(event: event, action: .newCloudWorkspace) {
#if DEBUG
            cmuxDebugLog("shortcut.action name=newCloudWorkspace \(debugShortcutRouteSnapshot(event: event))")
#endif
            return performNewCloudWorkspaceOnResolvedMachineAction(
                preferredWindow: mainWindowForShortcutEvent(event),
                debugSource: "shortcut.cmdY"
            )
        }

        if matchConfiguredShortcut(event: event, action: .newCloudMachine) {
#if DEBUG
            cmuxDebugLog("shortcut.action name=newCloudMachine \(debugShortcutRouteSnapshot(event: event))")
#endif
            return performNewCloudMachineAction(event: event, debugSource: "shortcut.cmdShiftY")
        }

        // New Window: Cmd+Shift+N
        // Handled here instead of relying on SwiftUI's CommandGroup menu item because
        // after a browser panel has been shown, SwiftUI's menu dispatch can silently
        // consume the key equivalent without firing the action closure.
        if matchConfiguredShortcut(event: event, action: .newWindow) {
            openNewMainWindow(preferredWindow: mainWindowForShortcutEvent(event))
            return true
        }

        // Open Folder: Cmd+O
        // Handled here to prevent AppKit's default NSDocumentController from opening
        // the Documents folder when SwiftUI menu dispatch fails due to focus bugs.
        if matchConfiguredShortcut(event: event, action: .openFolder) {
            showOpenFolderPanel(preferredWindow: event.window)
            return true
        }

        // Check Show Notifications shortcut
        if matchConfiguredShortcut(event: event, action: .showNotifications) {
            toggleNotificationsPopover(animated: false, anchorView: fullscreenControlsViewModel?.notificationsAnchorView)
            return true
        }

        if matchConfiguredShortcut(event: event, action: .openDiffViewer) {
            // Shares the command palette's diff-open path; targets the event window's
            // focused workspace and beeps if it can't be opened (matching the palette).
            let manager = activeTabManagerForCommands(preferredWindow: mainWindowForShortcutEvent(event))
            if !openDiffViewerForFocusedWorkspace(for: manager) {
                NSSound.beep()
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .toggleRightSidebar) {
            // Escape AppKit's performKeyEquivalent animation context. Without
            // deferring the toggle, NSAnimationContext implicitly animates the
            // layout change.
            let preferredWindow = mainWindowForShortcutEvent(event) ?? event.window ?? shortcutRoutingActiveWindow
            DispatchQueue.main.async { [weak self, weak preferredWindow] in
                _ = self?.toggleRightSidebarInActiveMainWindow(preferredWindow: preferredWindow)
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .focusRightSidebar) {
            let preferredWindow = mainWindowForShortcutEvent(event)
#if DEBUG
            let beforeResponder = shortcutRoutingFirstResponder(preferredWindow: preferredWindow)
            dlog(
                "rs.focus.toggle.shortcut.begin event=\(NSWindow.keyDescription(event)) " +
                "preferred={\(debugWindowToken(preferredWindow))} fr=\(beforeResponder.map { String(describing: type(of: $0)) } ?? "nil") " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
#endif
            let result = toggleRightSidebarKeyboardFocusInActiveMainWindow(preferredWindow: preferredWindow)
#if DEBUG
            let afterResponder = shortcutRoutingFirstResponder(preferredWindow: preferredWindow)
            dlog(
                "rs.focus.toggle.shortcut.end result=\(result ? 1 : 0) " +
                "preferred={\(debugWindowToken(preferredWindow))} fr=\(afterResponder.map { String(describing: type(of: $0)) } ?? "nil") " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
#endif
            return true
        }

        if matchConfiguredShortcut(event: event, action: .sendFeedback) {
            guard let targetContext = preferredMainWindowContextForShortcuts(event: event),
                  let targetWindow = targetContext.window ?? windowForMainWindowId(targetContext.windowId) else {
                return false
            }
            setActiveMainWindow(targetWindow)
            bringToFront(targetWindow)
            NotificationCenter.default.post(name: .feedbackComposerRequested, object: targetWindow)
            return true
        }

        // Check Jump to Unread shortcut
        if matchConfiguredShortcut(event: event, action: .jumpToUnread) {
#if DEBUG
            if ProcessInfo.processInfo.environment["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" {
                writeJumpUnreadTestData(["jumpUnreadShortcutHandled": "1"])
            }
#endif
            jumpToLatestUnread()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .jumpToLastPrompt) {
            jumpToLastPromptFromUserCommand()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .toggleUnread) {
            toggleFocusedNotificationUnread(
                preferredWindow: mainWindowForShortcutEvent(event)
            )
            return true
        }

        if matchConfiguredShortcut(event: event, action: .markOldestUnreadAndJumpNext) {
            markFocusedNotificationAsOldestUnreadAndJumpToNextLatestUnread(
                preferredWindow: mainWindowForShortcutEvent(event)
            )
            return true
        }

        if matchConfiguredShortcut(event: event, action: .markAllNotificationsRead) {
            notificationStore?.markAllRead()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .clearAllNotifications) {
            notificationStore?.clearAll()
            return true
        }

        // Flash the currently focused panel so the user can visually confirm focus.
        if matchConfiguredShortcut(event: event, action: .triggerFlash) {
            if performFocusedDockShortcut(
                .triggerFlash,
                action: .triggerFlash,
                event: event
            ) {
                return true
            }
            let targetManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            targetManager?.triggerFocusFlash()
            return true
        }

        if handleAdjacentNavigationShortcut(event: event) { return true }

        if matchConfiguredShortcut(event: event, action: .toggleTerminalCopyMode) {
            if performFocusedDockShortcut(
                .toggleTerminalCopyMode,
                action: .toggleTerminalCopyMode,
                event: event
            ) {
                return true
            }
            let handled = tabManager?.toggleFocusedTerminalCopyMode() ?? false
#if DEBUG
            cmuxDebugLog(
                "shortcut.action name=toggleTerminalCopyMode handled=\(handled ? 1 : 0) " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
#endif
            // Only consume when a focused terminal actually handled the toggle.
            // Otherwise allow the event to continue through the responder chain.
            return handled
        }

        if matchConfiguredShortcut(event: event, action: .focusTextBoxInput) {
            if performFocusedDockShortcut(
                .focusTextBoxInput,
                action: .focusTextBoxInput,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            let handled = routedManager?.focusFocusedTerminalTextBoxInputOrTerminal() ?? false
            return handled
        }

        if matchConfiguredShortcut(event: event, action: .attachTextBoxFile) {
            if performFocusedDockShortcut(
                .attachTextBoxFile,
                action: .attachTextBoxFile,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            let handled = routedManager?.attachFileToFocusedTerminalTextBoxInput() ?? false
            return handled
        }

        if matchConfiguredShortcut(event: event, action: .sendCtrlFToTerminal) {
            if performFocusedDockShortcut(
                .sendCtrlFToTerminal,
                action: .sendCtrlFToTerminal,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            let handled = routedManager?.sendCtrlFToFocusedTerminal() ?? false
#if DEBUG
            cmuxDebugLog(
                "shortcut.action name=sendCtrlFToTerminal handled=\(handled ? 1 : 0) " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
#endif
            // Only consume when a focused terminal actually received the chord.
            return handled
        }

        if matchConfiguredShortcut(event: event, action: .sizeTerminalToMyWindow) {
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            if routedManager?.sizeFocusedTerminalToMyWindow() != true {
                NSSound.beep()
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .pasteLastScreenshot) {
            if performFocusedDockShortcut(
                .pasteLastScreenshot,
                action: .pasteLastScreenshot,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            if routedManager?.pasteLastScreenshotIntoFocusedTerminal() != true {
                NSSound.beep()
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .clearScreenKeepScrollback) {
            if performFocusedDockShortcut(
                .clearScreenKeepScrollback,
                action: .clearScreenKeepScrollback,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            let handled = routedManager?.clearFocusedTerminalKeepingScrollback() ?? false
#if DEBUG
            cmuxDebugLog(
                "shortcut.action name=clearScreenKeepScrollback handled=\(handled ? 1 : 0) " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
#endif
            // Only consume when a focused terminal actually performed the clear.
            return handled
        }

        // Workspace navigation: Cmd+Ctrl+] / Cmd+Ctrl+[
        if matchConfiguredShortcut(event: event, action: .nextSidebarTab) {
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
#if DEBUG
            let selected = routedManager?.selectedTabId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            cmuxDebugLog(
                "ws.shortcut dir=next repeat=\(event.isARepeat ? 1 : 0) keyCode=\(event.keyCode) selected=\(selected)"
            )
#endif
            routedManager?.selectNextTab()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .prevSidebarTab) {
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
#if DEBUG
            let selected = routedManager?.selectedTabId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            cmuxDebugLog(
                "ws.shortcut dir=prev repeat=\(event.isARepeat ? 1 : 0) keyCode=\(event.keyCode) selected=\(selected)"
            )
#endif
            routedManager?.selectPreviousTab()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .nextSidebarTabInGroup) {
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
#if DEBUG
            let selected = routedManager?.selectedTabId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            cmuxDebugLog(
                "ws.shortcut dir=next scope=group repeat=\(event.isARepeat ? 1 : 0) keyCode=\(event.keyCode) selected=\(selected)"
            )
#endif
            routedManager?.selectNextTab(scope: .focusedGroupMembers)
            return true
        }

        if matchConfiguredShortcut(event: event, action: .prevSidebarTabInGroup) {
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
#if DEBUG
            let selected = routedManager?.selectedTabId.map { String($0.uuidString.prefix(5)) } ?? "nil"
            cmuxDebugLog(
                "ws.shortcut dir=prev scope=group repeat=\(event.isARepeat ? 1 : 0) keyCode=\(event.keyCode) selected=\(selected)"
            )
#endif
            routedManager?.selectPreviousTab(scope: .focusedGroupMembers)
            return true
        }

        if matchConfiguredShortcut(event: event, action: .renameWorkspace) {
            return requestRenameWorkspaceViaCommandPalette(
                preferredWindow: commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
            )
        }

        if matchConfiguredShortcut(event: event, action: .groupSelectedWorkspaces) {
            // Only consume the event when grouping actually happened; otherwise
            // fall through so the dispatcher reaches the later
            // `.toggleReactGrab` check (default ⌘⇧G collides with React Grab
            // and grouping returns false when no multi-selection exists).
            if handleGroupSelectedWorkspacesShortcut(
                preferredWindow: commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
            ) {
                return true
            }
        }

        if matchConfiguredShortcut(event: event, action: .newWorkspaceGroup) {
            return createEmptyWorkspaceGroup(
                preferredWindow: commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
            )
        }

        if matchConfiguredShortcut(event: event, action: .toggleFocusedWorkspaceGroupCollapsed) {
            // Only consume the event when the toggle actually fired (focused
            // workspace was in a group). Otherwise fall through so a rebinding
            // that shares this chord with another action still works.
            if handleToggleFocusedWorkspaceGroupCollapsedShortcut(
                preferredWindow: commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
            ) {
                return true
            }
        }

        if matchConfiguredShortcut(event: event, action: .editWorkspaceDescription) {
#if DEBUG
            cmuxDebugLog(
                "shortcut.editWorkspaceDescription matched target={\(debugWindowToken(commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow))} " +
                "\(debugShortcutRouteSnapshot(event: event))"
            )
#endif
            return requestEditWorkspaceDescriptionViaCommandPalette(
                preferredWindow: commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
            )
        }

        if matchConfiguredShortcut(event: event, action: .markWorkspaceDone) {
            return handleMarkWorkspaceDoneShortcut(preferredWindow: commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow)
        }

        if matchConfiguredShortcut(event: event, action: .cycleWorkspaceStatus) {
            return handleCycleWorkspaceStatusShortcut(preferredWindow: commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow)
        }

        if matchConfiguredShortcut(event: event, action: .closeOtherTabsInPane) {
            if let targetWindow = event.window ?? shortcutRoutingActiveWindow,
               targetWindow.identifier?.rawValue == "cmux.settings" {
                targetWindow.performClose(nil)
            } else if performFocusedDockShortcut(
                .closeOtherTabsInPane,
                action: .closeOtherTabsInPane,
                event: event
            ) {
                return true
            } else {
                let targetWindow = event.window ?? shortcutRoutingActiveWindow
                if let terminalContext = focusedTerminalShortcutContext(preferredWindow: targetWindow) {
                    terminalContext.tabManager.closeOtherTabsInFocusedPaneWithConfirmation()
                } else {
                    tabManager?.closeOtherTabsInFocusedPaneWithConfirmation()
                }
            }
            return true
        }

        // The Close Tab shortcut must close the focused panel even if first-responder
        // momentarily lags on a browser NSTextView during split focus transitions.
        if matchConfiguredShortcut(event: event, action: .closeTab) {
            let panels = allLiveBrowserPanels()
            if closeDetachedInspectorWindowForCloseShortcut(event: event, panels: panels) {
                return true
            }
            let routedManager = tabManagerForFocusedCloseShortcut(event: event)
            // Browser popup windows primarily intercept the configured Close Tab shortcut
            // in BrowserPopupPanel. This AppDelegate path is a fallback for cases where
            // AppKit routes the event through the global shortcut handler first.
            if let targetWindow = auxiliaryWindowForFocusedCloseShortcut(event: event) {
#if DEBUG
                let route = targetWindow.identifier?.rawValue == "cmux.browser-popup" ? "browserPopup" : "auxWindow"
                cmuxDebugLog("shortcut.closeTab route=\(route)")
#endif
                targetWindow.performClose(nil)
                return true
            } else {
                if closeFocusedDockPanelForCommand(preferredWindow: mainWindowForFocusedCloseShortcut(event: event)) { return true }
                if let routedManager {
#if DEBUG
                    let selectedWorkspace = routedManager.selectedWorkspace
                    cmuxDebugLog(
                        "shortcut.closeTab route=workspaceModel workspace=\(selectedWorkspace?.id.uuidString.prefix(5) ?? "nil") " +
                        "panel=\(selectedWorkspace?.focusedPanelId?.uuidString.prefix(5) ?? "nil") " +
                        "selected=\(routedManager.selectedTabId?.uuidString.prefix(5) ?? "nil")"
                    )
#endif
                    routedManager.closeCurrentPanelWithConfirmation()
                } else {
#if DEBUG
                    cmuxDebugLog("shortcut.closeTab route=noManager")
#endif
                    return false
                }
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .closeWorkspace) {
            tabManagerForFocusedCloseShortcut(event: event)?.closeCurrentWorkspaceWithConfirmation()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .closeWindow) {
            guard let targetWindow = mainWindowForFocusedCloseShortcut(event: event) else {
                NSSound.beep()
                return true
            }
            _ = synchronizeActiveMainWindowContext(preferredWindow: targetWindow)
            closeWindowWithConfirmation(targetWindow)
            return true
        }

        if matchConfiguredShortcut(event: event, action: .renameTab) {
            if performFocusedDockShortcut(
                .renameSurface(
                    presentingWindow:
                        event.window ?? shortcutRoutingActiveWindow
                ),
                action: .renameTab,
                event: event
            ) {
                return true
            }
            let targetWindow = commandPaletteTargetWindow ?? event.window ?? shortcutRoutingActiveWindow
            requestCommandPaletteRenameTab(preferredWindow: targetWindow, source: "shortcut.renameTab")
            return true
        }

        // Numeric shortcuts for visible workspace rows (9 = last visible row). Always consume a matching
        // digit so Ghostty's goto_tab fallback cannot create a new window for an out-of-bounds index.
        if let digit = routableNumberedConfiguredShortcutDigit(event: event, action: .selectWorkspaceByNumber) {
            if openNotificationsPopoverRow(forDigit: digit, event: event) { return true }
            if let manager = tabManagerForNumberedShortcut(event: event),
               let targetIndex = manager.selectWorkspaceByNumber(digit) {
#if DEBUG
                cmuxDebugLog(
                    "shortcut.action name=workspaceDigit digit=\(digit) targetIndex=\(targetIndex) manager=\(debugManagerToken(manager)) \(debugShortcutRouteSnapshot(event: event))"
                )
#endif
            }
            return true
        }

        // Numeric shortcuts for surfaces: focused pane in split layout,
        // workspace Canvas order in Canvas layout (9 = last).
        if let digit = routableNumberedConfiguredShortcutDigit(event: event, action: .selectSurfaceByNumber) {
            if performFocusedDockShortcut(
                .selectSurface(number: digit),
                action: .selectSurfaceByNumber,
                event: event
            ) {
                return true
            }
            let manager = tabManagerForNumberedShortcut(event: event)
            if digit == 9 {
                manager?.selectLastSurface()
            } else {
                manager?.selectSurface(at: digit - 1)
            }
            return true
        }

        if handlePaneNumberShortcut(event) { return true }
        // Pane focus navigation (defaults to Cmd+Option+Arrow, but can be customized to letter/number keys).
        if matchConfiguredDirectionalShortcut(
            event: event,
            action: .focusLeft,
            arrowGlyph: "←",
            arrowKeyCode: 123
        ) || matchesGhosttyGotoSplitFallback(event: event, route: .direction(.left)) {
            if performFocusedDockShortcut(
                .focusPane(.left),
                action: .focusLeft,
                event: event
            ) {
                return true
            }
            let routedTabs = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            AppDelegate.moveMainAreaPaneFocus(.direction(.left), tabManager: routedTabs, window: shortcutRoutingKeyWindow)
#if DEBUG
            recordGotoSplitMoveIfNeeded(direction: .left)
#endif
            return true
        }
        if matchConfiguredDirectionalShortcut(
            event: event,
            action: .focusRight,
            arrowGlyph: "→",
            arrowKeyCode: 124
        ) || matchesGhosttyGotoSplitFallback(event: event, route: .direction(.right)) {
            if performFocusedDockShortcut(
                .focusPane(.right),
                action: .focusRight,
                event: event
            ) {
                return true
            }
            let routedTabs = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            AppDelegate.moveMainAreaPaneFocus(.direction(.right), tabManager: routedTabs, window: shortcutRoutingKeyWindow)
#if DEBUG
            recordGotoSplitMoveIfNeeded(direction: .right)
#endif
            return true
        }
        if matchConfiguredDirectionalShortcut(
            event: event,
            action: .focusUp,
            arrowGlyph: "↑",
            arrowKeyCode: 126
        ) || matchesGhosttyGotoSplitFallback(event: event, route: .direction(.up)) {
            if performFocusedDockShortcut(
                .focusPane(.up),
                action: .focusUp,
                event: event
            ) {
                return true
            }
            let routedTabs = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            AppDelegate.moveMainAreaPaneFocus(.direction(.up), tabManager: routedTabs, window: shortcutRoutingKeyWindow)
#if DEBUG
            recordGotoSplitMoveIfNeeded(direction: .up)
#endif
            return true
        }
        if matchConfiguredDirectionalShortcut(
            event: event,
            action: .focusDown,
            arrowGlyph: "↓",
            arrowKeyCode: 125
        ) || matchesGhosttyGotoSplitFallback(event: event, route: .direction(.down)) {
            if performFocusedDockShortcut(
                .focusPane(.down),
                action: .focusDown,
                event: event
            ) {
                return true
            }
            let routedTabs = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            AppDelegate.moveMainAreaPaneFocus(.direction(.down), tabManager: routedTabs, window: shortcutRoutingKeyWindow)
#if DEBUG
            recordGotoSplitMoveIfNeeded(direction: .down)
#endif
            return true
        }

        // Pane focus cycling. `focusPreviousPane` / `focusNextPane` are the
        // cmux-owned rebindable entries (default unbound). Ghostty's imported
        // goto_split:previous/next triggers (⌘[ / ⌘] in Ghostty's macOS
        // defaults) remain compatibility fallbacks that yield to any live
        // configured shortcut (matchesGhosttyGotoSplitFallback), so a bound
        // Focus Back/Forward keeps ⌘[ / ⌘] on global focus history.
        if matchConfiguredShortcut(event: event, action: .focusPreviousPane) ||
            matchesGhosttyGotoSplitFallback(event: event, route: .previous) {
            if performFocusedDockShortcut(
                .cyclePaneFocus(forward: false),
                action: .focusPreviousPane,
                event: event
            ) {
                return true
            }
            let routedTabs = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            let moved = AppDelegate.moveMainAreaPaneFocus(.previous, tabManager: routedTabs, window: shortcutRoutingKeyWindow)
#if DEBUG
            if moved, let workspace = routedTabs?.selectedWorkspace {
                GotoSplitCycleUITestSupport().recordCycleMoveIfNeeded(
                    tabManager: routedTabs,
                    tabId: workspace.id,
                    forward: false
                )
            }
#endif
            return true
        }

        if matchConfiguredShortcut(event: event, action: .focusNextPane) ||
            matchesGhosttyGotoSplitFallback(event: event, route: .next) {
            if performFocusedDockShortcut(
                .cyclePaneFocus(forward: true),
                action: .focusNextPane,
                event: event
            ) {
                return true
            }
            let routedTabs = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            let moved = AppDelegate.moveMainAreaPaneFocus(.next, tabManager: routedTabs, window: shortcutRoutingKeyWindow)
#if DEBUG
            if moved, let workspace = routedTabs?.selectedWorkspace {
                GotoSplitCycleUITestSupport().recordCycleMoveIfNeeded(
                    tabManager: routedTabs,
                    tabId: workspace.id,
                    forward: true
                )
            }
#endif
            return true
        }

        if matchConfiguredShortcut(event: event, action: .toggleSplitZoom) {
            if performFocusedDockShortcut(
                .togglePaneZoom,
                action: .toggleSplitZoom,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            performToggleSplitZoomShortcut(tabManager: routedManager)
#if DEBUG
            if routedManager?.selectedWorkspace?.layoutMode != .canvas {
                recordGotoSplitZoomIfNeeded(tabManager: routedManager)
            }
#endif
            return true
        }
        let workspaceTerminalFontSizeActions: [KeyboardShortcutSettings.Action] = [
            .increaseWorkspaceTerminalFontSize,
            .decreaseWorkspaceTerminalFontSize,
            .resetWorkspaceTerminalFontSize,
        ]
        let workspaceTerminalFontSizeAction = preferredMatchingShortcutAction(
            event: event,
            actions: workspaceTerminalFontSizeActions
        )
        let equalizeSplitsMatches = matchConfiguredShortcut(event: event, action: .equalizeSplits)
        // These defaults are new. If their stroke was already assigned to any
        // explicit action that has not consumed the event earlier, keep routing
        // so that action's existing handler below retains upgrade precedence.
        let matchingExplicitActionShouldPreemptFontSizeDefault =
            workspaceTerminalFontSizeAction.map {
                explicitShortcutOverrideShouldPreemptImplicitDefault(
                    event: event,
                    matchedAction: $0,
                    actionFamily: workspaceTerminalFontSizeActions
                )
            } ?? false
        // Equalize moved to a previously free default. Preserve an older
        // explicit binding on that stroke until the user explicitly assigns
        // equalize there too.
        let matchingExplicitActionShouldPreemptEqualizeDefault =
            equalizeSplitsMatches
            && explicitShortcutOverrideShouldPreemptImplicitDefault(
                event: event,
                matchedAction: .equalizeSplits,
                actionFamily: [.equalizeSplits]
            )
        if let workspaceTerminalFontSizeAction,
           !matchingExplicitActionShouldPreemptFontSizeDefault {
            let routedContext = preferredMainWindowContextForShortcutRouting(event: event)
            let routedTabs = routedContext?.tabManager ?? tabManager
            if let selectedWorkspace = routedTabs?.selectedWorkspace {
                let originatingSurface = resolvedShortcutEventWindow(event)?
                    .firstResponder
                    .cmuxStrictOwningGhosttyView()?
                    .terminalSurface
                let enqueueOutcome =
                    enqueueWorkspaceTerminalFontSizeChange(
                        workspaceTerminalFontSizeAction,
                        workspace: selectedWorkspace,
                        tabManager: routedTabs,
                        deferFlush: event.isARepeat
                    )
                switch enqueueOutcome {
                case .rejected:
                    NSSound.beep()
                case .acceptedMutation:
                    // The font mutation fans out across the workspace. Attribute
                    // the handled input only to the responder that originated it.
                    originatingSurface?.didReceiveExplicitInput()
                    originatingSurface?.didAcceptExplicitInput()
                case .consumedWithoutMutation:
                    break
                }
            }
            return true
        }
        if handlePaneSizingShortcut(event: event, equalize: equalizeSplitsMatches && !matchingExplicitActionShouldPreemptEqualizeDefault) {
            return true
        }
        // Canvas layout actions share one executor with the palette, View
        // menu, and the canvas.* socket verbs.
        for action in KeyboardShortcutSettings.Action.canvasActions {
            if matchConfiguredShortcut(event: event, action: action),
               let canvasAction = action.canvasAction {
                if let workspace = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager.selectedWorkspace
                    ?? tabManager?.selectedWorkspace {
                    CanvasActionExecutor(workspace: workspace).perform(canvasAction)
                }
                return true
            }
        }
        // Configured split actions.
        if matchConfiguredShortcut(event: event, action: .splitRight) {
#if DEBUG
            cmuxDebugLog("shortcut.action name=splitRight \(debugShortcutRouteSnapshot(event: event))")
#endif
            // When the Dock owns keyboard focus, split the focused Dock pane
            // instead of the main area (checked before the transient-focus
            // suppression, which only guards main-terminal states).
            if routeSplitToFocusedDock(
                kind: .terminal,
                direction: .right,
                action: .splitRight,
                preferredWindow: event.window
            ) {
                return true
            }
            if shouldSuppressSplitShortcutForTransientTerminalFocusState(direction: .right) {
                return true
            }
            _ = performSplitShortcut(
                direction: .right,
                preferredWindow: event.window ?? shortcutRoutingActiveWindow
            )
            return true
        }

        if matchConfiguredShortcut(event: event, action: .splitDown) {
#if DEBUG
            cmuxDebugLog("shortcut.action name=splitDown \(debugShortcutRouteSnapshot(event: event))")
#endif
            if routeSplitToFocusedDock(
                kind: .terminal,
                direction: .down,
                action: .splitDown,
                preferredWindow: event.window
            ) {
                return true
            }
            if shouldSuppressSplitShortcutForTransientTerminalFocusState(direction: .down) {
                return true
            }
            _ = performSplitShortcut(
                direction: .down,
                preferredWindow: event.window ?? shortcutRoutingActiveWindow
            )
            return true
        }

        if matchConfiguredShortcut(event: event, action: .splitBrowserRight) {
#if DEBUG
            cmuxDebugLog("shortcut.action name=splitBrowserRight \(debugShortcutRouteSnapshot(event: event))")
#endif
            if routeSplitToFocusedDock(
                kind: .browser,
                direction: .right,
                action: .splitBrowserRight,
                preferredWindow: event.window
            ) {
                return true
            }
            _ = performBrowserSplitShortcut(direction: .right)
            return true
        }

        if matchConfiguredShortcut(event: event, action: .splitBrowserDown) {
#if DEBUG
            cmuxDebugLog("shortcut.action name=splitBrowserDown \(debugShortcutRouteSnapshot(event: event))")
#endif
            if routeSplitToFocusedDock(
                kind: .browser,
                direction: .down,
                action: .splitBrowserDown,
                preferredWindow: event.window
            ) {
                return true
            }
            _ = performBrowserSplitShortcut(direction: .down)
            return true
        }

        // Legacy Ctrl+Tab has no configurable action of its own. It
        // intentionally reuses nextSurface/prevSurface for Dock ownership so
        // both strokes follow the same routing classification.
        if matchesLegacyNextSurfaceShortcut(event: event) {
            if performFocusedDockShortcut(
                .selectNextSurface,
                action: .nextSurface,
                event: event
            ) {
                return true
            }
            (preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager)?.selectNextSurface()
            return true
        }
        if matchesLegacyPreviousSurfaceShortcut(event: event) {
            if performFocusedDockShortcut(
                .selectPreviousSurface,
                action: .prevSurface,
                event: event
            ) {
                return true
            }
            (preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager)?.selectPreviousSurface()
            return true
        }

        // New surface: Cmd+T
        if matchConfiguredShortcut(event: event, action: .newSurface) {
            if routeCreateToFocusedDock(
                .terminal,
                focusAddressBar: false,
                action: .newSurface,
                preferredWindow: event.window
            ) != nil {
                return true
            }
            tabManager?.newSurface()
            return true
        }

        // Open browser: Cmd+Shift+L
        if matchConfiguredShortcut(event: event, action: .openBrowser) {
            if routeCreateToFocusedDock(
                .browser,
                focusAddressBar: true,
                action: .openBrowser,
                preferredWindow: event.window
            ) != nil {
                return true
            }
            _ = openBrowserAndFocusAddressBar(insertAtEnd: true)
            return true
        }

        if matchConfiguredShortcut(event: event, action: .focusBrowserAddressBar) {
            if let dock = focusedDockStoreForShortcut(
                action: .focusBrowserAddressBar,
                preferredWindow: event.window
            ),
            let focusedPanelId = dock.focusedPanelId,
            let focusedBrowser = dock.browserPanel(
                for: focusedPanelId
            ) {
                focusBrowserAddressBar(in: focusedBrowser)
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(
                event: event
            )?.tabManager ?? tabManager
            if let focusedPanel = routedManager?.focusedWorkspaceBrowserPanel {
                focusBrowserAddressBar(in: focusedPanel)
                return true
            }

            if let browserAddressBarFocusedPanelId,
               focusBrowserAddressBar(panelId: browserAddressBarFocusedPanelId) {
                return true
            }

            if openBrowserAndFocusAddressBar(insertAtEnd: true) != nil {
                return true
            }
        }

        if matchConfiguredShortcut(event: event, action: .focusHistoryBack) {
            if performFocusedDockShortcut(
                .focusHistoryBack,
                action: .focusHistoryBack,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            if routedManager?.navigateBack() != true {
                NSSound.beep()
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .focusHistoryForward) {
            if performFocusedDockShortcut(
                .focusHistoryForward,
                action: .focusHistoryForward,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            if routedManager?.navigateForward() != true {
                NSSound.beep()
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .focusHistoryLast) {
            if performFocusedDockShortcut(
                .focusHistoryLast,
                action: .focusHistoryLast,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            if routedManager?.navigateToLastFocused() != true {
                NSSound.beep()
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .focusHistoryLastSurface) {
            if performFocusedDockShortcut(
                .focusHistoryLastSurface,
                action: .focusHistoryLastSurface,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            if routedManager?.navigateToLastFocusedSurface() != true {
                NSSound.beep()
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .focusHistoryLastWorkspace) {
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            if routedManager?.navigateToLastFocusedWorkspace() != true {
                NSSound.beep()
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .toggleBrowserFocusMode) {
            // Reached only when focus mode is off (the active-focus-mode bypass
            // returns earlier), so this enters focus mode for the focused browser.
            // Exit stays double-Escape, which is forwarded to the page first.
            guard let focusedBrowserPanel = shortcutEventBrowserPanel(event),
                  focusedBrowserPanel.canToggleBrowserFocusMode else {
                return false
            }
            _ = focusedBrowserPanel.toggleBrowserFocusMode(reason: "configuredShortcut", focusWebView: true)
            return true
        }
        if let handled = handleBrowserDesignModeShortcut(event) { return handled }
        if matchConfiguredShortcut(event: event, action: .browserBack) {
            guard let focusedBrowserPanel = shortcutEventBrowserPanel(event) else {
                return false
            }
            focusedBrowserPanel.goBack()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .browserForward) {
            guard let focusedBrowserPanel = shortcutEventBrowserPanel(event) else {
                return false
            }
            focusedBrowserPanel.goForward()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .browserReload) {
            guard let focusedBrowserPanel = shortcutEventBrowserPanel(event) else {
                return false
            }
            reloadBrowserPanelForShortcut(focusedBrowserPanel)
            return true
        }

        if matchConfiguredShortcut(event: event, action: .browserHardReload) {
            guard let focusedBrowserPanel = shortcutEventBrowserPanel(event) else {
                return false
            }
            hardReloadBrowserPanelForShortcut(focusedBrowserPanel)
            return true
        }

        // Safari defaults:
        // - Option+Command+I => Show/Toggle Web Inspector
        // - Option+Command+C => Show JavaScript Console
        if matchConfiguredShortcut(event: event, action: .toggleBrowserDeveloperTools) {
#if DEBUG
            logDeveloperToolsShortcutSnapshot(phase: "toggle.pre", event: event)
#endif
            let didHandle = shortcutEventBrowserPanel(event)?.toggleDeveloperTools() ?? false
#if DEBUG
            logDeveloperToolsShortcutSnapshot(phase: "toggle.post", event: event, didHandle: didHandle)
            DispatchQueue.main.async { [weak self] in
                self?.logDeveloperToolsShortcutSnapshot(phase: "toggle.tick", didHandle: didHandle)
            }
#endif
            if !didHandle { NSSound.beep() }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .showBrowserJavaScriptConsole) {
#if DEBUG
            logDeveloperToolsShortcutSnapshot(phase: "console.pre", event: event)
#endif
            let didHandle = shortcutEventBrowserPanel(event)?.showDeveloperToolsConsole() ?? false
#if DEBUG
            logDeveloperToolsShortcutSnapshot(phase: "console.post", event: event, didHandle: didHandle)
            DispatchQueue.main.async { [weak self] in
                self?.logDeveloperToolsShortcutSnapshot(phase: "console.tick", didHandle: didHandle)
            }
#endif
            if !didHandle { NSSound.beep() }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .toggleReactGrab) {
            if performFocusedDockShortcut(
                .toggleReactGrab,
                action: .toggleReactGrab,
                event: event
            ) {
                return true
            }
            let didHandle = tabManager?.toggleReactGrabFromCurrentFocus() ?? false
            if !didHandle { NSSound.beep() }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .browserZoomIn) { return performBrowserOrTextPreviewZoomShortcut(event: event, action: .browserZoomIn) }

        if matchConfiguredShortcut(event: event, action: .browserZoomOut) { return performBrowserOrTextPreviewZoomShortcut(event: event, action: .browserZoomOut) }

        if matchConfiguredShortcut(event: event, action: .browserZoomReset) { return performBrowserOrTextPreviewZoomShortcut(event: event, action: .browserZoomReset) }
        if matchConfiguredShortcut(event: event, action: .toggleFileEditorWordWrap) { return shortcutFocusedSavingTextView(in: resolvedShortcutEventWindow(event))?.toggleFilePreviewWordWrap() ?? false }
        if matchConfiguredShortcut(event: event, action: .markdownZoomIn) {
            return shortcutEventMarkdownPanel(event)?.zoomIn() ?? false
        }

        if matchConfiguredShortcut(event: event, action: .markdownZoomOut) {
            return shortcutEventMarkdownPanel(event)?.zoomOut() ?? false
        }

        if matchConfiguredShortcut(event: event, action: .markdownZoomReset) {
            return shortcutEventMarkdownPanel(event)?.resetZoom() ?? false
        }

        if matchConfiguredShortcut(event: event, action: .findInDirectory) {
            return focusFileSearchInActiveMainWindow(preferredWindow: resolvedShortcutEventWindow(event))
        }

        if matchConfiguredShortcut(event: event, action: .findNext) {
            guard !shouldLetFocusedBrowserOwnFindShortcut(event) else {
                return false
            }
            if performFocusedDockShortcut(
                .findNext,
                action: .findNext,
                event: event
            ) {
                return true
            }
            restoreFocusedMainPanelFocusForShortcut(event: event)
            tabManager?.findNext()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .findPrevious) {
            guard !shouldLetFocusedBrowserOwnFindShortcut(event) else {
                return false
            }
            if performFocusedDockShortcut(
                .findPrevious,
                action: .findPrevious,
                event: event
            ) {
                return true
            }
            restoreFocusedMainPanelFocusForShortcut(event: event)
            tabManager?.findPrevious()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .hideFind) {
            guard !shouldLetFocusedBrowserOwnFindShortcut(event) else {
                return false
            }
            if performFocusedDockShortcut(
                .hideFind,
                action: .hideFind,
                event: event
            ) {
                return true
            }
            restoreFocusedMainPanelFocusForShortcut(event: event)
            tabManager?.hideFind()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .useSelectionForFind) {
            if performFocusedDockShortcut(
                .useSelectionForFind,
                action: .useSelectionForFind,
                event: event
            ) {
                return true
            }
            restoreFocusedMainPanelFocusForShortcut(event: event)
            tabManager?.searchSelection()
            return true
        }

        if matchConfiguredShortcut(event: event, action: .reopenPreviousSession) {
            if !reopenPreviousSession() {
                NSSound.beep()
            }
            return true
        }

        if matchConfiguredShortcut(event: event, action: .reopenClosedWorkspace) {
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            _ = reopenMostRecentlyClosedWorkspace(preferredTabManager: routedManager)
            return true
        }

        if matchConfiguredShortcut(event: event, action: .reopenClosedBrowserPanel) {
            if performFocusedDockShortcut(
                .reopenClosedPanel,
                action: .reopenClosedBrowserPanel,
                event: event
            ) {
                return true
            }
            let routedManager = preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
            _ = reopenMostRecentlyClosedItem(preferredTabManager: routedManager)
            return true
        }

        return false
    }

    /// Runs a workspace terminal font size action from a non-keyboard
    /// entrypoint (command palette) through the same coordinator enqueue as
    /// the keyboard shortcut.
    ///
    /// - Returns: Whether a workspace resolved and the change was not rejected.
    @discardableResult
    func performWorkspaceTerminalFontSizeAction(
        _ action: KeyboardShortcutSettings.Action,
        preferredWindow: NSWindow? = nil
    ) -> Bool {
        let routedTabs = activeTabManagerForCommands(
            preferredWindow: preferredWindow ?? shortcutRoutingActiveWindow
        )
        guard let workspace = routedTabs?.selectedWorkspace else { return false }
        switch enqueueWorkspaceTerminalFontSizeChange(
            action,
            workspace: workspace,
            tabManager: routedTabs,
            deferFlush: false
        ) {
        case .rejected:
            return false
        case .acceptedMutation, .consumedWithoutMutation:
            return true
        }
    }

    private func enqueueWorkspaceTerminalFontSizeChange(
        _ action: KeyboardShortcutSettings.Action,
        workspace: Workspace,
        tabManager: TabManager?,
        deferFlush: Bool
    ) -> WorkspaceTerminalFontSizeShortcutOutcome {
        if action == .resetWorkspaceTerminalFontSize, deferFlush {
            return .consumedWithoutMutation
        }
        let change: WorkspaceTerminalFontSizeChange
        if action == .resetWorkspaceTerminalFontSize {
            change = .resetThen([])
        } else {
            let delta: Float32 =
                action == .increaseWorkspaceTerminalFontSize ? 1 : -1
            change = .relative([delta])
        }
        guard let tabManager,
              let context = mainWindowContext(for: tabManager) else {
            return .consumedWithoutMutation
        }
#if DEBUG
        if let override =
                context
                    .debugWorkspaceTerminalFontSizeEnqueueResultOverride {
            return override ? .acceptedMutation : .rejected
        }
#endif
        let accepted = context.workspaceTerminalFontSizeCoordinator.enqueue(
            change,
            workspaceId: workspace.id,
            deferFlush: deferFlush
        )
        return accepted ? .acceptedMutation : .rejected
    }


    func shouldSuppressSplitShortcutForTransientTerminalFocusState(
        direction: SplitDirection? = nil,
        tabManager preferredTabManager: TabManager? = nil
    ) -> Bool {
        let targetTabManager = preferredTabManager ?? tabManager
        guard let targetTabManager,
              let workspace = targetTabManager.selectedWorkspace,
              let terminalPanel = workspace.focusedTerminalInputTarget()?.panel else {
            return false
        }

        let hostedView = terminalPanel.hostedView
        let hostedSize = hostedView.bounds.size
        let hostedHiddenInHierarchy = hostedView.isHiddenOrHasHiddenAncestor
        let hostedAttachedToWindow = terminalPanel.surface.isViewInWindow
        let firstResponderIsWindow = shortcutRoutingKeyWindow?.firstResponder is NSWindow

        let shouldSuppress = shouldSuppressSplitShortcutForTransientTerminalFocusInputs(
            firstResponderIsWindow: firstResponderIsWindow,
            hostedSize: hostedSize,
            hostedHiddenInHierarchy: hostedHiddenInHierarchy,
            hostedAttachedToWindow: hostedAttachedToWindow
        )
        guard shouldSuppress else { return false }

        targetTabManager.reconcileFocusedPanelFromFirstResponderForKeyboard()

#if DEBUG
        let directionLabel = direction.map { String(describing: $0) } ?? "splitGeometry"
        let firstResponderType = shortcutRoutingKeyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        cmuxDebugLog(
            "split.shortcut suppressed dir=\(directionLabel) reason=transient_focus_state " +
            "fr=\(firstResponderType) hidden=\(hostedHiddenInHierarchy ? 1 : 0) " +
            "attached=\(hostedAttachedToWindow ? 1 : 0) " +
            "frame=\(String(format: "%.1fx%.1f", hostedSize.width, hostedSize.height))"
        )
#endif
        return true
    }

#if DEBUG
    private func logBrowserZoomShortcutTrace(
        stage: String,
        event: NSEvent,
        flags: NSEvent.ModifierFlags,
        chars: String,
        action: BrowserZoomShortcutAction? = nil,
        handled: Bool? = nil
    ) {
        guard browserZoomShortcutTraceCandidate(
            flags: flags,
            chars: chars,
            keyCode: event.keyCode,
            literalChars: event.characters
        ) else {
            return
        }

        let keyWindow = NSApp.keyWindow
        let firstResponderType = keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let panel = tabManager?.focusedBrowserPanel
        let panelToken = panel.map { String($0.id.uuidString.prefix(8)) } ?? "nil"
        let panelZoom = panel?.webView.pageZoom ?? -1
        var line =
            "zoom.shortcut stage=\(stage) event=\(NSWindow.keyDescription(event)) " +
            "chars='\(chars)' flags=\(browserZoomShortcutTraceFlagsString(flags)) " +
            "action=\(browserZoomShortcutTraceActionString(action)) keyWin=\(keyWindow?.windowNumber ?? -1) " +
            "fr=\(firstResponderType) panel=\(panelToken) zoom=\(String(format: "%.3f", panelZoom)) " +
            "addrBarId=\(browserAddressBarFocusedPanelId?.uuidString.prefix(8) ?? "nil")"
        if let handled {
            line += " handled=\(handled ? 1 : 0)"
        }
        cmuxDebugLog(line)
    }

    private func browserFocusStateSnapshot() -> String {
        let selected = tabManager?.selectedTabId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        let focused = tabManager?.selectedWorkspace?.focusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        let addressBar = browserAddressBarFocusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        let keyWindow = NSApp.keyWindow?.windowNumber ?? -1
        let firstResponderType = NSApp.keyWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        return "selected=\(selected) focused=\(focused) addr=\(addressBar) keyWin=\(keyWindow) fr=\(firstResponderType)"
    }

    private func redactedDebugURL(_ url: URL?) -> String {
        guard let url else { return "nil" }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return "<invalid>"
        }
        components.user = nil
        components.password = nil
        components.query = nil
        components.fragment = nil
        return components.string ?? "<redacted>"
    }
#endif

    @discardableResult
    func focusBrowserAddressBar(panelId: UUID) -> Bool {
        guard let tabManager,
              let workspace = tabManager.selectedWorkspace,
              let panel = workspace.browserPanel(for: panelId) else {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.route panel=\(panelId.uuidString.prefix(5)) " +
                "result=miss \(browserFocusStateSnapshot())"
            )
#endif
            return false
        }
#if DEBUG
        cmuxDebugLog(
            "browser.focus.addressBar.route panel=\(panel.id.uuidString.prefix(5)) " +
            "workspace=\(workspace.id.uuidString.prefix(5)) result=hit \(browserFocusStateSnapshot())"
        )
#endif
        workspace.focusPanel(panel.id)
#if DEBUG
        let focusedAfter = workspace.focusedPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil"
        cmuxDebugLog(
            "browser.focus.addressBar.route panel=\(panel.id.uuidString.prefix(5)) " +
            "workspace=\(workspace.id.uuidString.prefix(5)) focusedAfter=\(focusedAfter)"
        )
#endif
        return focusBrowserAddressBar(in: panel)
    }

    @discardableResult
    func openBrowserAndFocusAddressBar(url: URL? = nil, insertAtEnd: Bool = false) -> UUID? {
        guard BrowserAvailabilitySettings.isEnabled() else {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.openAndFocus result=blocked_browser_disabled " +
                "insertAtEnd=\(insertAtEnd ? 1 : 0) url=\(redactedDebugURL(url))"
            )
#endif
            return nil
        }
        leaveChiefHome(in: tabManager)

        let preferredProfileID =
            tabManager?.focusedBrowserPanel?.profileID
            ?? tabManager?.selectedWorkspace?.preferredBrowserProfileID
        guard let panelId = tabManager?.openBrowser(
            url: url,
            preferredProfileID: preferredProfileID,
            insertAtEnd: insertAtEnd
        ) else {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.openAndFocus result=open_failed insertAtEnd=\(insertAtEnd ? 1 : 0) " +
                "url=\(redactedDebugURL(url)) \(browserFocusStateSnapshot())"
            )
#endif
            return nil
        }
#if DEBUG
        cmuxDebugLog(
            "browser.focus.openAndFocus result=open_ok panel=\(panelId.uuidString.prefix(5)) " +
            "insertAtEnd=\(insertAtEnd ? 1 : 0) url=\(redactedDebugURL(url))"
        )
#endif
#if DEBUG
        let didFocus = focusBrowserAddressBar(panelId: panelId)
        cmuxDebugLog(
            "browser.focus.openAndFocus result=focus_request panel=\(panelId.uuidString.prefix(5)) " +
            "focused=\(didFocus ? 1 : 0) \(browserFocusStateSnapshot())"
        )
#else
        _ = focusBrowserAddressBar(panelId: panelId)
#endif
        return panelId
    }

    @discardableResult
    func openSidebarExtensionBrowser(from anchorView: NSView?, title: String) -> UUID? {
        // Defensive gate: the extensions browser is part of the experimental
        // Extensions feature. Its entry points are hidden while disabled, but
        // guard here too so no other path can open it.
        guard CmuxExtensionSidebarSelection.isEnabled else { return nil }
        let preferredWindow = anchorView?.window ?? shortcutRoutingActiveWindow
        let targetTabManager = synchronizeActiveMainWindowContext(preferredWindow: preferredWindow)
        guard let workspace = targetTabManager?.selectedWorkspace,
              let paneId = workspace.bonsplitController.focusedPaneId ?? workspace.bonsplitController.allPaneIds.first else {
            return nil
        }

        return workspace.newSidebarExtensionBrowserSurface(
            inPane: paneId,
            title: title,
            focus: true
        )?.id
    }

    @discardableResult
    func focusBrowserAddressBar(in panel: BrowserPanel) -> Bool {
        guard let requestId = panel.requestAddressBarFocus(
            selectionIntent: .selectAll
        ) else {
            if browserAddressBarFocusedPanelId == panel.id {
                browserAddressBarFocusedPanelId = nil
            }
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.request panel=\(panel.id.uuidString.prefix(5)) " +
                "result=chromeless \(browserFocusStateSnapshot())"
            )
#endif
            return false
        }
#if DEBUG
        cmuxDebugLog(
            "browser.focus.addressBar.request panel=\(panel.id.uuidString.prefix(5)) " +
            "request=\(requestId.uuidString.prefix(8)) \(browserFocusStateSnapshot())"
        )
#endif
        browserAddressBarFocusedPanelId = panel.id
#if DEBUG
        cmuxDebugLog(
            "browser.focus.addressBar.sticky panel=\(panel.id.uuidString.prefix(5)) " +
            "request=\(requestId.uuidString.prefix(8)) \(browserFocusStateSnapshot())"
        )
#endif
        NotificationCenter.default.post(name: .browserFocusAddressBar, object: panel.id)
#if DEBUG
        cmuxDebugLog(
            "browser.focus.addressBar.notify panel=\(panel.id.uuidString.prefix(5)) " +
            "request=\(requestId.uuidString.prefix(8))"
        )
#endif
        return true
    }

    func focusedBrowserAddressBarPanelId() -> UUID? {
        browserAddressBarFocusedPanelId
    }

    func focusedBrowserOmnibarField(for event: NSEvent, in window: NSWindow?) -> OmnibarNativeTextField? {
        let panelId = focusedBrowserAddressBarPanelIdForShortcutEvent(event)
        return browserOmnibarField(panelId: panelId, in: window)
    }

    func clearBrowserAddressBarFocus(panelId: UUID, reason: String) {
        guard browserAddressBarFocusedPanelId == panelId else { return }
        browserAddressBarFocusedPanelId = nil
        stopBrowserOmnibarSelectionRepeat()
#if DEBUG
        cmuxDebugLog("addressBar CLEAR panelId=\(panelId.uuidString.prefix(8)) reason=\(reason)")
#endif
    }

    func focusedBrowserAddressBarPanelIdForShortcutEvent(_ event: NSEvent) -> UUID? {
        let shortcutWindow = resolvedShortcutEventWindow(event) ?? shortcutRoutingActiveWindow
        let shortcutResponder = shortcutWindow?.firstResponder
        let responderPanelId = isBrowserOmnibarResponder(shortcutResponder)
            ? browserOmnibarPanelId(for: shortcutResponder)
            : nil

        guard let context = preferredMainWindowContextForShortcutRouting(event: event) else {
#if DEBUG
            let candidatePanelId = responderPanelId ?? browserAddressBarFocusedPanelId
            guard let candidatePanelId else { return nil }
            cmuxDebugLog(
                "browser.focus.addressBar.shortcutContext panel=\(candidatePanelId.uuidString.prefix(5)) " +
                "accepted=0 reason=no_context event=\(NSWindow.keyDescription(event))"
            )
#endif
            return nil
        }

        let intentPanelId = browserAddressBarIntentPanelId(in: context, window: shortcutWindow)
        guard let panelId = responderPanelId ?? browserAddressBarFocusedPanelId ?? intentPanelId else { return nil }

        guard let panel = browserAddressBarShortcutPanel(
            panelId: panelId,
            in: context
        ) else {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.shortcutContext panel=\(panelId.uuidString.prefix(5)) " +
                "accepted=0 reason=panel_not_in_active_host " +
                "host=\(browserAddressBarShortcutHostDescription(in: context)) " +
                "event=\(NSWindow.keyDescription(event))"
            )
#endif
            return nil
        }

        if let responderPanelId {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.shortcutContext panel=\(responderPanelId.uuidString.prefix(5)) " +
                "accepted=1 reason=omnibar_responder " +
                "host=\(browserAddressBarShortcutHostDescription(in: context)) " +
                "event=\(NSWindow.keyDescription(event))"
            )
#endif
            return responderPanelId
        }

        if intentPanelId == panelId, browserAddressBarFocusedPanelId == nil {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.shortcutContext panel=\(panelId.uuidString.prefix(5)) " +
                "accepted=1 reason=addressbar_intent " +
                "host=\(browserAddressBarShortcutHostDescription(in: context)) " +
                "event=\(NSWindow.keyDescription(event))"
            )
#endif
            return panelId
        }

        let liveOmnibarFieldExists = browserOmnibarField(panelId: panelId, in: shortcutWindow) != nil
        let trackedPanelMatchesShortcutResponder = browserPanel(panel, ownsShortcutResponder: shortcutResponder, in: shortcutWindow)
        let trackingContext = BrowserAddressBarTrackingContext(
            trackedPanelMatchesWebView: trackedPanelMatchesShortcutResponder,
            omnibarResponderActive: false,
            preferredFocusIntentIsAddressBar: panel.preferredFocusIntent == .addressBar,
            suppressesWebViewFocus: panel.shouldSuppressWebViewFocus(),
            pointerInitiatedWebFocus: false,
            liveOmnibarFieldExists: liveOmnibarFieldExists
        )
        if shouldPreserveBrowserAddressBarTrackingDuringWebViewFocus(trackingContext) {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.shortcutContext panel=\(panelId.uuidString.prefix(5)) " +
                "accepted=1 reason=tracked_omnibar_field " +
                "host=\(browserAddressBarShortcutHostDescription(in: context)) " +
                "event=\(NSWindow.keyDescription(event))"
            )
#endif
            return panelId
        }

        if shouldPreserveBrowserAddressBarTrackingDuringTransientShortcutResponder(
            for: panel,
            responder: shortcutResponder,
            in: shortcutWindow,
            liveOmnibarFieldExists: liveOmnibarFieldExists
        ) {
#if DEBUG
            cmuxDebugLog(
                "browser.focus.addressBar.shortcutContext panel=\(panelId.uuidString.prefix(5)) " +
                "accepted=1 reason=transient_omnibar_focus " +
                "host=\(browserAddressBarShortcutHostDescription(in: context)) " +
                "event=\(NSWindow.keyDescription(event))"
            )
#endif
            return panelId
        }

#if DEBUG
        let focusedPanel = browserAddressBarShortcutFocusedPanelId(in: context)
            .map { String($0.uuidString.prefix(5)) } ?? "nil"
        cmuxDebugLog(
            "browser.focus.addressBar.shortcutContext panel=\(panelId.uuidString.prefix(5)) " +
            "accepted=0 reason=responder_not_omnibar responder=\(shortcutResponder.map { String(describing: type(of: $0)) } ?? "nil") " +
            "pending=\(panel.pendingAddressBarFocusRequestId != nil ? 1 : 0) focusedPanel=\(focusedPanel) " +
            "host=\(browserAddressBarShortcutHostDescription(in: context)) " +
            "event=\(NSWindow.keyDescription(event))"
        )
#endif
        return nil
    }

    private func shouldPreserveBrowserAddressBarTrackingDuringTransientShortcutResponder(
        for panel: BrowserPanel,
        responder: NSResponder?,
        in window: NSWindow?,
        liveOmnibarFieldExists: Bool
    ) -> Bool {
        guard browserAddressBarFocusedPanelId == panel.id else { return false }
        guard panel.preferredFocusIntent == .addressBar else { return false }
        guard panel.shouldSuppressWebViewFocus() ||
            liveOmnibarFieldExists ||
            panel.pendingAddressBarFocusRequestId != nil else {
            return false
        }

        guard let responder else { return true }
        if let window, responder === window {
            return true
        }
        if responder is NSWindow {
            return true
        }
        if browserOmnibarPanelId(for: responder) == panel.id {
            return true
        }
        if responder.cmuxStrictOwningGhosttyView() != nil {
            return false
        }
        if responder is NSTextView || responder is NSTextField {
            return false
        }
        if let window, panel.ownedFocusIntent(for: responder, in: window) != nil {
            return false
        }
        return false
    }

    private func browserAddressBarIntentPanelId(
        in context: MainWindowContext,
        window: NSWindow?
    ) -> UUID? {
        guard let panel = focusedBrowserAddressBarShortcutPanel(in: context),
              panel.preferredFocusIntent == .addressBar,
              let field = browserOmnibarField(panelId: panel.id, in: window) else {
            return nil
        }

        guard panel.shouldSuppressWebViewFocus() || field.currentEditor() != nil else {
            return nil
        }
        return panel.id
    }

    private func browserAddressBarShortcutPanel(
        panelId: UUID,
        in context: MainWindowContext
    ) -> BrowserPanel? {
        if let mode = context.keyboardFocusCoordinator.activeRightSidebarMode {
            guard mode == .dock else { return nil }
            return existingWindowDock(forWindowId: context.windowId)?
                .browserPanel(for: panelId)
        }
        return context.tabManager.selectedWorkspace?
            .browserPanel(for: panelId)
    }

    private func focusedBrowserAddressBarShortcutPanel(
        in context: MainWindowContext
    ) -> BrowserPanel? {
        guard let panelId = browserAddressBarShortcutFocusedPanelId(
            in: context
        ) else {
            return nil
        }
        return browserAddressBarShortcutPanel(
            panelId: panelId,
            in: context
        )
    }

    private func browserAddressBarShortcutFocusedPanelId(
        in context: MainWindowContext
    ) -> UUID? {
        if let mode = context.keyboardFocusCoordinator.activeRightSidebarMode {
            guard mode == .dock else { return nil }
            return existingWindowDock(forWindowId: context.windowId)?
                .focusedPanelId
        }
        return context.tabManager.selectedWorkspace?.focusedPanelId
    }

    private func browserAddressBarShortcutHostDescription(
        in context: MainWindowContext
    ) -> String {
        if let mode = context.keyboardFocusCoordinator.activeRightSidebarMode {
            if mode == .dock {
                return "windowDock=\(context.windowId.uuidString.prefix(5))"
            }
            return "rightSidebar=\(mode.rawValue)"
        }
        let workspaceId = context.tabManager.selectedWorkspace?.id
            .uuidString.prefix(5) ?? "nil"
        return "workspace=\(workspaceId)"
    }

    private func browserPanel(
        _ panel: BrowserPanel,
        ownsShortcutResponder responder: NSResponder?,
        in window: NSWindow?
    ) -> Bool {
        guard let responder, let window else { return false }
        if browserOmnibarPanelId(for: responder) == panel.id {
            return true
        }
        if case .browser(.webView)? = panel.ownedFocusIntent(for: responder, in: window) {
            return true
        }
        return false
    }

    private func browserOmnibarOwnerView(for responder: NSResponder?) -> NSView? {
        guard let responder else { return nil }

        if let textView = responder as? NSTextView,
           textView.isFieldEditor,
           let delegateView = textView.delegate as? NSView,
           delegateView.identifier == browserOmnibarTextFieldIdentifier {
            return delegateView
        }

        let ownerView = keyRoutingOwnerView(for: responder)
        guard ownerView?.identifier == browserOmnibarTextFieldIdentifier else { return nil }
        return ownerView
    }

    private func isBrowserOmnibarResponder(_ responder: NSResponder?) -> Bool {
        guard let ownerView = browserOmnibarOwnerView(for: responder) else { return false }

        if let fieldEditor = responder as? NSTextView,
           fieldEditor.isFieldEditor {
            return (ownerView as? NSTextField)?.currentEditor() === fieldEditor
        }

        return true
    }

    private func shouldPreserveBrowserAddressBarTracking(
        for panel: BrowserPanel,
        trackedPanelMatchesWebView: Bool,
        pointerInitiatedWebFocus: Bool = false,
        in window: NSWindow? = nil
    ) -> Bool {
        guard browserAddressBarFocusedPanelId == panel.id else { return false }
        let resolvedWindow = window ?? panel.webView.window
        let trackingContext = BrowserAddressBarTrackingContext(
            trackedPanelMatchesWebView: trackedPanelMatchesWebView,
            omnibarResponderActive: isBrowserOmnibarResponder(resolvedWindow?.firstResponder),
            preferredFocusIntentIsAddressBar: panel.preferredFocusIntent == .addressBar,
            suppressesWebViewFocus: panel.shouldSuppressWebViewFocus(),
            pointerInitiatedWebFocus: pointerInitiatedWebFocus,
            liveOmnibarFieldExists: browserOmnibarField(panelId: panel.id, in: resolvedWindow) != nil
        )
        return shouldPreserveBrowserAddressBarTrackingDuringWebViewFocus(trackingContext)
    }

    @discardableResult
    func requestBrowserAddressBarFocus(panelId: UUID) -> Bool {
        focusBrowserAddressBar(panelId: panelId)
    }

    private func controlOmnibarSelectionDelta(
        hasFocusedAddressBar: Bool,
        flags: NSEvent.ModifierFlags,
        chars: String
    ) -> Int? {
        browserOmnibarSelectionDeltaForControlNavigation(
            hasFocusedAddressBar: hasFocusedAddressBar,
            flags: flags,
            chars: chars
        )
    }

    private func dispatchBrowserOmnibarSelectionMove(panelId: UUID, delta: Int) {
        browserOmnibarSelectionRepeat.dispatchSelectionMove(panelID: panelId, delta: delta)
    }

    private func startBrowserOmnibarSelectionRepeatIfNeeded(panelId: UUID, keyCode: UInt16, delta: Int) {
        browserOmnibarSelectionRepeat.startRepeatIfNeeded(panelID: panelId, keyCode: keyCode, delta: delta)
    }

    private func stopBrowserOmnibarSelectionRepeat() {
        browserOmnibarSelectionRepeat.stopRepeat()
    }

    private func handleBrowserOmnibarSelectionRepeatLifecycleEvent(_ event: NSEvent) {
        switch event.type {
        case .keyUp:
            browserOmnibarSelectionRepeat.noteKeyUp(keyCode: event.keyCode)
        case .flagsChanged:
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            browserOmnibarSelectionRepeat.noteFlagsChanged(
                shouldContinue: browserOmnibarShouldContinueControlNavigationRepeat(flags: flags),
                flagsRawValue: flags.rawValue
            )
        default:
            break
        }
    }

#if DEBUG
    private func developerToolsShortcutProbeKind(event: NSEvent) -> String? {
        guard event.type == .keyDown else { return nil }
        if matchConfiguredShortcut(event: event, action: .toggleBrowserDeveloperTools) {
            return "toggle.configured"
        }
        if matchConfiguredShortcut(event: event, action: .showBrowserJavaScriptConsole) {
            return "console.configured"
        }

        let chars = (event.charactersIgnoringModifiers ?? "").lowercased()
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == [.command, .option] {
            if chars == "i" || event.keyCode == 34 {
                return "toggle.literal"
            }
            if chars == "c" || event.keyCode == 8 {
                return "console.literal"
            }
        }
        return nil
    }

    private func logDeveloperToolsShortcutSnapshot(
        phase: String,
        event: NSEvent? = nil,
        didHandle: Bool? = nil
    ) {
        let keyWindow = NSApp.keyWindow
        let firstResponder = keyWindow?.firstResponder
        let firstResponderType = firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let firstResponderPtr = firstResponder.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
        let eventDescription = event.map(NSWindow.keyDescription) ?? "none"
        if let browser = tabManager?.focusedBrowserPanel {
            var line =
                "browser.devtools shortcut=\(phase) panel=\(browser.id.uuidString.prefix(5)) " +
                "\(browser.debugDeveloperToolsStateSummary()) \(browser.debugDeveloperToolsGeometrySummary()) " +
                "keyWin=\(keyWindow?.windowNumber ?? -1) fr=\(firstResponderType)@\(firstResponderPtr) event=\(eventDescription)"
            if let didHandle {
                line += " handled=\(didHandle ? 1 : 0)"
            }
            cmuxDebugLog(line)
            return
        }
        var line =
            "browser.devtools shortcut=\(phase) panel=nil keyWin=\(keyWindow?.windowNumber ?? -1) " +
            "fr=\(firstResponderType)@\(firstResponderPtr) event=\(eventDescription)"
        if let didHandle {
            line += " handled=\(didHandle ? 1 : 0)"
        }
        cmuxDebugLog(line)
    }
#endif

    @discardableResult
    func performSplitShortcut(direction: SplitDirection, preferredWindow: NSWindow? = nil) -> Bool {
        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
        let terminalContext = focusedTerminalShortcutContext(preferredWindow: targetWindow)
        _ = synchronizeActiveMainWindowContext(preferredWindow: targetWindow)
        leaveChiefHome(in: terminalContext?.tabManager ?? tabManager)

        let directionLabel: String
        switch direction {
        case .left: directionLabel = "left"
        case .right: directionLabel = "right"
        case .up: directionLabel = "up"
        case .down: directionLabel = "down"
        }

        #if DEBUG
        let keyWindow = shortcutRoutingKeyWindow
        let firstResponder = keyWindow?.firstResponder
        let firstResponderType = firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        let firstResponderPtr = firstResponder.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
        let firstResponderWindow: Int = {
            if let v = firstResponder as? NSView {
                return v.window?.windowNumber ?? -1
            }
            if let w = firstResponder as? NSWindow {
                return w.windowNumber
            }
            return -1
        }()
        let splitContext = "keyWin=\(keyWindow?.windowNumber ?? -1) mainWin=\(NSApp.mainWindow?.windowNumber ?? -1) fr=\(firstResponderType)@\(firstResponderPtr) frWin=\(firstResponderWindow)"
        if let browser = tabManager?.focusedBrowserPanel {
            let webWindow = browser.webView.window?.windowNumber ?? -1
            let webSuperview = browser.webView.superview.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
            cmuxDebugLog("split.shortcut dir=\(directionLabel) pre panel=\(browser.id.uuidString.prefix(5)) \(browser.debugDeveloperToolsStateSummary()) webWin=\(webWindow) webSuper=\(webSuperview) \(splitContext)")
        } else {
            cmuxDebugLog("split.shortcut dir=\(directionLabel) pre panel=nil \(splitContext)")
        }
        #endif

        let didCreateSplit: Bool = {
            if let terminalContext {
                if let workspace = terminalContext.tabManager.tabs.first(where: { $0.id == terminalContext.workspaceId }),
                   workspace.layoutMode == .canvas {
                    return workspace.openNewCanvasPane(
                        type: .terminal,
                        focus: true,
                        direction: direction.canvasDirection
                    ) != nil
                }
                return terminalContext.tabManager.createSplitOutcome(
                    tabId: terminalContext.workspaceId,
                    surfaceId: terminalContext.panelId,
                    direction: direction
                ).isAccepted
            }
            if let workspace = tabManager?.selectedWorkspace,
               workspace.layoutMode == .canvas {
                return workspace.openNewCanvasPane(
                    type: .terminal,
                    focus: true,
                    direction: direction.canvasDirection
                ) != nil
            }
            return tabManager?.createSplitOutcome(direction: direction).isAccepted ?? false
        }()
#if DEBUG
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            let keyWindow = self?.shortcutRoutingKeyWindow
            let firstResponder = keyWindow?.firstResponder
            let firstResponderType = firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            let firstResponderPtr = firstResponder.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
            let firstResponderWindow: Int = {
                if let v = firstResponder as? NSView {
                    return v.window?.windowNumber ?? -1
                }
                if let w = firstResponder as? NSWindow {
                    return w.windowNumber
                }
                return -1
            }()
            let splitContext = "keyWin=\(keyWindow?.windowNumber ?? -1) mainWin=\(NSApp.mainWindow?.windowNumber ?? -1) fr=\(firstResponderType)@\(firstResponderPtr) frWin=\(firstResponderWindow)"
            if let browser = self?.tabManager?.focusedBrowserPanel {
                let webWindow = browser.webView.window?.windowNumber ?? -1
                let webSuperview = browser.webView.superview.map { String(describing: Unmanaged.passUnretained($0).toOpaque()) } ?? "nil"
                cmuxDebugLog("split.shortcut dir=\(directionLabel) post panel=\(browser.id.uuidString.prefix(5)) \(browser.debugDeveloperToolsStateSummary()) webWin=\(webWindow) webSuper=\(webSuperview) \(splitContext)")
            } else {
                cmuxDebugLog("split.shortcut dir=\(directionLabel) post panel=nil \(splitContext)")
            }
        }
        recordGotoSplitSplitIfNeeded(direction: direction)
#endif
        return didCreateSplit
    }

    /// Allow AppKit-backed browser surfaces (WKWebView) to route non-menu shortcuts
    /// through the same app-level shortcut handler used by the local key monitor.
    @discardableResult
    func handleBrowserSurfaceKeyEquivalent(_ event: NSEvent) -> Bool {
        handleConfiguredShortcutKeyEquivalent(event)
    }

    /// Route AppKit key-equivalent fallbacks through the same configured shortcut
    /// dispatcher as the local key monitor before any stale menu item can run.
    @discardableResult
    func handleConfiguredShortcutKeyEquivalent(_ event: NSEvent) -> Bool {
        handleCustomShortcut(event: event)
    }

    /// Route numbered workspace/surface key-equivalent fallbacks through the same
    /// app shortcut dispatcher before terminal-owned non-Command keys go to Ghostty.
    @discardableResult
    func handleRoutableNumberedShortcutKeyEquivalent(_ event: NSEvent) -> Bool {
        guard eventCouldMatchNumberedShortcutDigit(event) else {
            return false
        }
        guard routableNumberedConfiguredShortcutDigit(event: event, action: .selectWorkspaceByNumber) != nil ||
            routableNumberedConfiguredShortcutDigit(event: event, action: .selectSurfaceByNumber) != nil else {
            return false
        }
        return handleCustomShortcut(event: event)
    }

    /// WebKit can consume the configured Find shortcut as a browser find key equivalent before SwiftUI
    /// command actions run. Keep this pre-menu route narrow so normal menu-backed
    /// browser shortcuts such as New Workspace, Close Tab, and Reload Page still use AppKit.
    @discardableResult
    func handleBrowserSurfaceKeyEquivalentBeforeMainMenu(_ event: NSEvent) -> Bool {
        if matchConfiguredShortcut(event: event, action: .find) {
            if performFocusedDockShortcut(
                .startFind,
                action: .find,
                event: event
            ) {
                return true
            }
            let shortcutWindow = resolvedShortcutEventWindow(event)
            cmuxRememberFindSelectionBeforePanelFocusMove(tabManager: tabManager, window: shortcutWindow ?? shortcutRoutingKeyWindow); return performFindShortcutInActiveMainWindow(preferredWindow: shortcutWindow)
        }
        if matchConfiguredShortcut(event: event, action: .findInDirectory) {
            return focusFileSearchInActiveMainWindow(preferredWindow: resolvedShortcutEventWindow(event))
        }
        return false
    }

    @discardableResult
    func requestRenameWorkspaceViaCommandPalette(preferredWindow: NSWindow? = nil) -> Bool {
        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
        requestCommandPaletteRenameWorkspace(
            preferredWindow: targetWindow,
            source: "shortcut.renameWorkspace"
        )
        return true
    }

    @discardableResult
    func handleToggleFocusedWorkspaceGroupCollapsedShortcut(preferredWindow: NSWindow? = nil) -> Bool {
        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
        let resolvedTabManager: TabManager? = contextForMainWindow(targetWindow)?.tabManager ?? self.tabManager
        guard let tabManager = resolvedTabManager else { return false }
        guard let focusedId = tabManager.selectedTabId,
              let groupId = tabManager.tabs.first(where: { $0.id == focusedId })?.groupId else {
            // Don't consume the event when the focused workspace isn't in a
            // group — let the matched chord propagate (no React Grab
            // collision here, but stay consistent with the group-create
            // shortcut's fall-through policy).
            return false
        }
        tabManager.toggleWorkspaceGroupCollapsed(groupId: groupId)
        return true
    }

    @discardableResult
    func createEmptyWorkspaceGroup(tabManager explicitTabManager: TabManager? = nil, preferredWindow: NSWindow? = nil) -> Bool {
        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
        let resolvedTabs: TabManager? = explicitTabManager ?? contextForMainWindow(targetWindow)?.tabManager ?? self.tabManager
        guard let tabs = resolvedTabs, tabs.selectedTab?.isRemoteTmuxMirror != true else { return false }
        return tabs.createWorkspaceGroup(name: "") != nil
    }

    @discardableResult
    func handleGroupSelectedWorkspacesShortcut(preferredWindow: NSWindow? = nil) -> Bool {
        // Resolve the TabManager for the preferred/key/main window first so
        // multi-window users get the group created in the window they were
        // looking at. Fall back to the app-level tabManager only if no window
        // context resolves.
        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
        let resolvedTabManager: TabManager? = contextForMainWindow(targetWindow)?.tabManager ?? self.tabManager
        guard let tabManager = resolvedTabManager else { return false }
        let selectedSet = tabManager.sidebarSelectedWorkspaceIds
        // sidebarSelectedWorkspaceIds is a Set; sort by tabs[] order so the
        // anchor is placed before the first sidebar-visible selected workspace
        // (createWorkspaceGroup uses the first child to position the anchor).
        let orderedSelectedIds: [UUID] = selectedSet.isEmpty
            ? []
            : tabManager.tabs.compactMap { selectedSet.contains($0.id) ? $0.id : nil }
        // Only consume the shortcut when there's an explicit sidebar
        // multi-selection. Anything ≤ 1 falls through so ⌘⇧G keeps working as
        // React Grab's default in browser/terminal contexts. A single-tab
        // group can still be created via right-click → New Group from
        // Workspace. `sidebarSelectedWorkspaceIds` is normally synced to the
        // focused workspace (clearSidebarMultiSelection sets it to a
        // singleton after keyboard nav), so the singleton case must be
        // treated the same as "no selection."
        guard orderedSelectedIds.count >= 2 else { return false }
        let candidateIds: [UUID] = orderedSelectedIds
        // Match the workspace context-menu eligibility filter so the shortcut
        // doesn't silently create an anchor-only group when every selected
        // target is already an existing group's anchor.
        let existingAnchorIds = Set(tabManager.workspaceGroups.compactMap(\.liveAnchorWorkspaceId))
        let eligibleIds: [UUID] = candidateIds.filter { id in
            tabManager.tabs.contains(where: { $0.id == id }) && !existingAnchorIds.contains(id)
        }
        guard eligibleIds.count >= 2 else {
            // Don't consume the event — let it propagate to the next handler
            // (e.g. toggleReactGrab on the default Cmd+Shift+G binding) so
            // the user gets the next-best action instead of a dead key. The
            // shortcut contract is "multi-select then ⌘⇧G"; single-workspace
            // groups are only created from the right-click context menu, so
            // a 2-row sidebar selection where only one survives the
            // pinned/anchor filter should also fall through.
            return false
        }
        // No name prompt: TabManager auto-names ("Group N"). Rename via the
        // header context menu.
        tabManager.createWorkspaceGroup(name: "", childWorkspaceIds: eligibleIds)
        return true
    }

    @discardableResult
    func requestEditWorkspaceDescriptionViaCommandPalette(preferredWindow: NSWindow? = nil) -> Bool {
        let targetWindow = preferredWindow ?? shortcutRoutingActiveWindow
#if DEBUG
        cmuxDebugLog(
            "shortcut.editWorkspaceDescription request target={\(debugWindowToken(targetWindow))} " +
            "fr=\(targetWindow?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil")"
        )
#endif
        requestCommandPaletteEditWorkspaceDescription(
            preferredWindow: targetWindow,
            source: "shortcut.editWorkspaceDescription"
        )
        return true
    }

#if DEBUG
    // Debug/test hook: allow socket-driven shortcut simulation to reuse the same shortcut routing
    // logic as the local NSEvent monitor, without relying on AppKit event monitor behavior for
    // synthetic NSEvents.
    func debugHandleCustomShortcut(event: NSEvent) -> Bool {
        handleCustomShortcut(event: event)
    }

    // Debug/test hook: mirrors local monitor routing (keyDown + keyUp lifecycle).
    func debugHandleShortcutMonitorEvent(event: NSEvent) -> Bool {
        if event.type == .systemDefined {
            return false
        }
        if event.type == .keyDown {
            return handleCustomShortcut(event: event)
        }
        handleBrowserOmnibarSelectionRepeatLifecycleEvent(event)
        return clearEscapeSuppressionForKeyUp(event: event, consumeIfSuppressed: true)
    }

    func debugMatchesConfiguredShortcut(
        event: NSEvent,
        action: KeyboardShortcutSettings.Action
    ) -> Bool {
        matchConfiguredShortcut(event: event, action: action)
    }

    func debugMarkCommandPaletteOpenPending(window: NSWindow) {
        markCommandPaletteOpenRequested(for: window)
    }

    @discardableResult
    func debugSetCommandPalettePendingOpenAge(window: NSWindow, age: TimeInterval) -> Bool {
        guard let windowId = mainWindowId(for: window) else { return false }
        commandPaletteWindowStore.setPendingOpenAge(
            windowId,
            now: ProcessInfo.processInfo.systemUptime,
            age: age
        )
        return true
    }

    // Test hook: remap a window context under a detached window key so direct
    // ObjectIdentifier(window) lookups fail and fallback logic is exercised.
    @discardableResult
    func debugInjectWindowContextKeyMismatch(windowId: UUID) -> Bool {
        guard let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }),
              let window = context.window ?? windowForMainWindowId(windowId) else {
            return false
        }

        let detachedWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 16, height: 16),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        debugDetachedContextWindows.append(detachedWindow)

        guard mainWindowLifecycleCoordinator.reindex(
            context,
            lookupKey: ObjectIdentifier(detachedWindow)
        ) else {
            return false
        }
        context.window = window
        return true
    }
#endif

    private func findButton(in view: NSView, titled title: String) -> NSButton? {
        if let button = view as? NSButton, button.title == title {
            return button
        }
        for subview in view.subviews {
            if let found = findButton(in: subview, titled: title) {
                return found
            }
        }
        return nil
    }

    private func findStaticText(in view: NSView, equals text: String) -> Bool {
        if let field = view as? NSTextField, field.stringValue == text {
            return true
        }
        for subview in view.subviews {
            if findStaticText(in: subview, equals: text) {
                return true
            }
        }
        return false
    }

    @discardableResult
    func handleBrowserPopupCloseShortcutKeyEquivalent(event: NSEvent, popupWindow: NSWindow) -> Bool {
        guard event.type == .keyDown else {
            clearConfiguredShortcutChordState()
            return false
        }
        guard !KeyboardShortcutRecorderActivity.isAnyRecorderActive else {
            clearConfiguredShortcutChordState()
            return false
        }

        let configuredShortcutEventWindowNumber = configuredShortcutChordWindowNumber(for: event)
        if let pendingConfiguredShortcutChord,
           pendingConfiguredShortcutChord.windowNumber == configuredShortcutEventWindowNumber {
            activeConfiguredShortcutChordPrefixForCurrentEvent = pendingConfiguredShortcutChord.firstStroke
        } else {
            activeConfiguredShortcutChordPrefixForCurrentEvent = nil
        }
        pendingConfiguredShortcutChord = nil
        defer {
            activeConfiguredShortcutChordPrefixForCurrentEvent = nil
            clearShortcutEventFocusContextCache(for: event)
        }

        if matchConfiguredShortcut(event: event, action: .closeTab) {
#if DEBUG
            cmuxDebugLog("popup.panel.closeShortcut close")
#endif
            popupWindow.performClose(nil)
            return true
        }
        if activeConfiguredShortcutChordPrefixForCurrentEvent == nil,
           armConfiguredShortcutChordIfNeeded(event: event, actions: [.closeTab]) {
#if DEBUG
            cmuxDebugLog("popup.panel.closeShortcut armChord")
#endif
            return true
        }
        return false
    }

    private func matchConfiguredShortcut(event: NSEvent, shortcut: StoredShortcut) -> Bool {
        shortcutMatcher.matches(
            event: event,
            shortcut: shortcut,
            activeChordPrefix: activeConfiguredShortcutChordPrefixForCurrentEvent
        )
    }

    func matchConfiguredShortcut(event: NSEvent, action: KeyboardShortcutSettings.Action) -> Bool {
        KeyboardShortcutSettings.shortcutBindings(for: action).contains { binding in
            guard binding.whenClause.evaluate(
                shortcutWhenClauseContext(for: action, clause: binding.whenClause, event: event)
            ) else {
                return false
            }
            return matchConfiguredShortcut(event: event, shortcut: binding.shortcut)
        }
    }

    /// `shortcuts.when` gates opening Search; visible Search owns its toggle so
    /// the auxiliary popover's transient focus context cannot prevent dismissal.
    func globalSearchShortcutWhenClauseAllows(event: NSEvent) -> Bool {
        GlobalSearchCoordinator.shared.isPaletteVisible()
            || shortcutWhenClauseAllows(action: .globalSearch, event: event)
    }

    /// Whether `action`'s effective `when` clause (its `shortcuts.when` override,
    /// or its built-in context default) is satisfied by the event's focus state.
    /// Gates every focus-scoped shortcut, including the numbered workspace/surface
    /// handlers that previously ignored context (issue #5189).
    func shortcutWhenClauseAllows(action: KeyboardShortcutSettings.Action, event: NSEvent) -> Bool {
        KeyboardShortcutSettings.shortcutBindings(for: action).contains { binding in
            binding.whenClause.evaluate(
                shortcutWhenClauseContext(for: action, clause: binding.whenClause, event: event)
            )
        }
    }

    /// Resolves a right-sidebar mode shortcut after applying the action's
    /// effective `when` clause.
    func rightSidebarModeShortcut(for event: NSEvent) -> RightSidebarMode? {
        let shortcutWindow = resolvedShortcutEventWindow(event) ?? event.window ?? shortcutRoutingActiveWindow
        if shortcutRoutingShouldBypassForPrintableOptionText(event: event),
           shortcutResponderHasMarkedText(shortcutWindow?.firstResponder) {
            return nil
        }
        return KeyboardShortcutSettingsObserver.shared.rightSidebarModeShortcutMatcher.modeShortcut(for: event) { [self] entry in
            entry.whenClause.evaluate(
                shortcutWhenClauseContext(for: entry.action, clause: entry.whenClause, event: event)
            )
        }
    }

    fileprivate func shouldForwardBrowserSurfaceShortcutToTerminal(_ event: NSEvent) -> Bool {
        return KeyboardShortcutSettings.Action.allCases.contains {
            $0.shortcutContext.forwardsMenuEquivalentToFocusedTerminal &&
                !$0.isBrowserContentShortcut &&
                // This is the menu-miss fallback: preserve the configured
                // stroke forwarding behavior even when the action's content
                // focus clause is unavailable in this window.
                KeyboardShortcutSettings.shortcutBindings(for: $0).contains {
                    matchConfiguredShortcut(event: event, shortcut: $0.shortcut)
                }
        }
    }

    private func numberedConfiguredShortcutDigit(
        event: NSEvent,
        action: KeyboardShortcutSettings.Action
    ) -> Int? {
        for binding in KeyboardShortcutSettings.shortcutBindings(for: action) {
            guard binding.whenClause.evaluate(
                shortcutWhenClauseContext(for: action, clause: binding.whenClause, event: event)
            ) else { continue }
            let shortcut = binding.shortcut
            if let prefix = activeConfiguredShortcutChordPrefixForCurrentEvent {
                guard let secondStroke = shortcut.secondStroke,
                      shortcut.firstStroke == prefix else {
                    continue
                }
                if let digit = shortcutMatcher.numberedDigit(event: event, stroke: secondStroke) {
                    return digit
                }
            } else if let digit = shortcutMatcher.numberedDigit(event: event, shortcut: shortcut) {
                return digit
            }
        }
        return nil
    }

    func routableNumberedConfiguredShortcutDigit(
        event: NSEvent,
        action: KeyboardShortcutSettings.Action
    ) -> Int? {
        if let digit = numberedConfiguredShortcutDigit(event: event, action: action), shortcutWhenClauseAllows(action: action, event: event) { return digit }
        return nil
    }

    func tabManagerForNumberedShortcut(event: NSEvent) -> TabManager? {
        preferredMainWindowContextForShortcutRouting(event: event)?.tabManager ?? tabManager
    }

    func matchConfiguredDirectionalShortcut(
        event: NSEvent,
        action: KeyboardShortcutSettings.Action,
        arrowGlyph: String,
        arrowKeyCode: UInt16
    ) -> Bool {
        return KeyboardShortcutSettings.shortcutBindings(for: action).contains { binding in
            guard binding.whenClause.evaluate(
                shortcutWhenClauseContext(for: action, clause: binding.whenClause, event: event)
            ) else { return false }
            let shortcut = binding.shortcut
            if let prefix = activeConfiguredShortcutChordPrefixForCurrentEvent {
                guard let secondStroke = shortcut.secondStroke,
                      shortcut.firstStroke == prefix else { return false }
                return shortcutMatcher.matchesDirectional(
                    event: event,
                    stroke: secondStroke,
                    arrowGlyph: arrowGlyph,
                    arrowKeyCode: arrowKeyCode
                )
            }
            return shortcutMatcher.matchesDirectional(
                event: event,
                shortcut: shortcut,
                arrowGlyph: arrowGlyph,
                arrowKeyCode: arrowKeyCode
            )
        }
    }

    func configuredShortcutChordWindowNumber(for event: NSEvent) -> Int? {
        if let window = mainWindowForShortcutEvent(event) {
            return window.windowNumber
        }
        if let window = event.window {
            return window.windowNumber
        }
        return event.windowNumber > 0 ? event.windowNumber : nil
    }

    func armConfiguredShortcutChordIfNeeded(
        event: NSEvent,
        actions: [KeyboardShortcutSettings.Action],
        shortcuts: [StoredShortcut] = []
    ) -> Bool {
        var seen = Set<StoredShortcut>()
        let configuredBindings = actions.flatMap { action in
            KeyboardShortcutSettings.shortcutBindings(for: action).compactMap { binding -> StoredShortcut? in
                guard binding.whenClause.evaluate(
                    shortcutWhenClauseContext(for: action, clause: binding.whenClause, event: event)
                ) else { return nil }
                return binding.shortcut
            }
        } + shortcuts
        for shortcut in configuredBindings {
            guard seen.insert(shortcut).inserted else { continue }
            guard shortcut.hasChord else { continue }
            if matchShortcutStroke(event: event, stroke: shortcut.firstStroke) {
                pendingConfiguredShortcutChord = PendingConfiguredShortcutChord(
                    firstStroke: shortcut.firstStroke,
                    windowNumber: configuredShortcutChordWindowNumber(for: event)
                )
                return true
            }
        }
        return false
    }

    func configuredCmuxShortcutActions(
        for context: MainWindowContext?
    ) -> [CmuxResolvedConfigAction] {
        context?.cmuxConfigStore?.shortcutActions() ?? []
    }

    private func handleConfiguredCmuxShortcut(
        event: NSEvent,
        actions: [CmuxResolvedConfigAction],
        context: MainWindowContext?
    ) -> Bool {
        for action in actions {
            guard let shortcut = action.shortcut,
                  matchConfiguredShortcut(event: event, shortcut: shortcut) else {
                continue
            }
            return executeConfiguredCmuxActionShortcut(
                action,
                event: event,
                context: context
            )
        }
        return false
    }

    private func executeConfiguredCmuxActionShortcut(
        _ action: CmuxResolvedConfigAction,
        event: NSEvent,
        context: MainWindowContext?
    ) -> Bool {
        guard let context else { return false }
        return executeConfiguredCmuxAction(
            action,
            context: context,
            preferredWindow: event.window ?? shortcutRoutingActiveWindow
        )
    }

    /// Public entry for the sidebar group `+` right-click context menu: runs a
    /// resolved configured action and, on success for "new workspace" style
    /// builtIns, joins the newly-created workspace to the given group.
    @discardableResult
    func runWorkspaceGroupConfiguredAction(
        _ action: CmuxResolvedConfigAction,
        tabManager: TabManager,
        groupId: UUID
    ) -> Bool {
        guard let context = mainWindowContexts.values.first(where: { $0.tabManager === tabManager }) else {
            return false
        }
        let anchorId = tabManager.workspaceGroups.first { $0.id == groupId }?.liveAnchorWorkspaceId
        let groupPlacement: WorkspaceGroupNewPlacement = {
            let cwd = anchorId.flatMap { id in
                tabManager.tabs.first(where: { $0.id == id })?.currentDirectory
            }
            let configured = context.cmuxConfigStore?.resolveWorkspaceGroupConfig(forCwd: cwd)?.newWorkspacePlacement
            return configured
                ?? UserDefaultsSettingsClient(defaults: .standard).value(for: SettingCatalog().workspaceGroups.newWorkspacePlacement)
        }()
        // Short-circuit the built-in `newWorkspace` action: it must go through
        // createWorkspaceInGroup so the new workspace inherits the anchor's
        // cwd and honors the group's configured placement, matching
        // the bare `+` button. The generic executor below uses addWorkspace()
        // which skips both behaviors.
        if case .builtIn(.newWorkspace) = action.action {
            return tabManager.createWorkspaceInGroup(
                groupId: groupId,
                placement: groupPlacement,
                referenceWorkspaceId: anchorId
            ) != nil
        }
        // Snapshot tab ids BEFORE the action fires so the onExecuted callback
        // (which runs after any confirmation/authorization flow completes) can
        // diff against the pre-action state and join the newly-created
        // workspace to the group. The previous post-call diff missed actions
        // gated on a first-run trust prompt because the workspace doesn't
        // exist until the user grants permission.
        let beforeIds = Set(tabManager.tabs.map(\.id))
        // Group menu actions should run as if the anchor were the active
        // workspace: the executor derives the new workspace's cwd from
        // `context.tabManager.selectedWorkspace`, and a group menu item is
        // conceptually scoped to the anchor's cwd (that's how it was matched
        // in `workspaceGroups.byCwd` in the first place). Temporarily switch
        // selection to the anchor for the duration of the action; if the user
        // had a different workspace focused before, restore it once the
        // action's onExecuted fires. Skipped when no action workspace was
        // created so we don't strand selection on the anchor.
        let previousSelectedId = tabManager.selectedTabId
        if let anchorId, anchorId != previousSelectedId,
           tabManager.tabs.contains(where: { $0.id == anchorId }) {
            tabManager.selectedTabId = anchorId
        }
        var asyncObserverId: UUID?
        let onExecuted: () -> Void = { [weak tabManager, groupId, beforeIds, previousSelectedId, anchorId, groupPlacement, action] in
            guard let tabManager else { return }
            let afterIds = tabManager.tabs.map(\.id)
            var newlyCreatedId: UUID?
            for id in afterIds where !beforeIds.contains(id) {
                tabManager.addWorkspaceToGroup(
                    workspaceId: id,
                    groupId: groupId,
                    placement: groupPlacement,
                    referenceWorkspaceId: anchorId
                )
                newlyCreatedId = id
                break
            }
            // cloudVM launches a `cmux vm base open` process and returns before the
            // workspace appears in tabs[]. The synchronous diff above misses
            // it, so watch the tab list while the process is running. Process
            // completion also reports the created workspace UUID as an exact
            // fallback.
            if newlyCreatedId == nil, case .builtIn(.cloudVM) = action.action {
                asyncObserverId = ConfiguredGroupActionAsyncWorkspaceObserver.install(
                    tabManager: tabManager,
                    groupId: groupId,
                    knownIds: Set(afterIds),
                    placement: groupPlacement,
                    referenceWorkspaceId: anchorId
                )
            }
            // Restore the prior selection if the action didn't create a new
            // workspace (the gesture wasn't "go work in the new one") and
            // the previous selection still exists. When a new workspace was
            // created, leave it focused — that matches what the equivalent
            // bare `+` button does.
            if newlyCreatedId == nil,
               let previousSelectedId,
               previousSelectedId != tabManager.selectedTabId,
               tabManager.tabs.contains(where: { $0.id == previousSelectedId }) {
                tabManager.selectedTabId = previousSelectedId
            }
        }
        let onCloudVMCompletion: (CloudVMActionLauncher.Completion) -> Void = { [weak tabManager] completion in
            guard let tabManager, let asyncObserverId else { return }
            ConfiguredGroupActionAsyncWorkspaceObserver.finishPending(
                tabManager: tabManager,
                observerId: asyncObserverId,
                workspaceId: completion.succeeded ? completion.workspaceId : nil
            )
        }
        let didRun = executeConfiguredCmuxAction(
            action,
            context: context,
            preferredWindow: resolvedWindow(for: context),
            onExecuted: onExecuted,
            onCloudVMCompletion: onCloudVMCompletion,
            destination: CloudWorkspaceGroupDestination(
                tabManager: tabManager,
                groupId: groupId,
                placement: groupPlacement,
                referenceWorkspaceId: anchorId,
                initialWorkspaceId: nil
            )
        )
        // executeConfiguredCmuxAction returns false when the action couldn't
        // start at all (unresolved action ref, missing target terminal, etc.).
        // In that case onExecuted will never fire, so restore the prior
        // selection here. The trust-prompt-cancelled window (action returns
        // true but the user later cancels) leaves selection on the anchor
        // until the user clicks something else; tradeoff documented at the
        // call site.
        if !didRun,
           let previousSelectedId,
           previousSelectedId != tabManager.selectedTabId,
           tabManager.tabs.contains(where: { $0.id == previousSelectedId }) {
            tabManager.selectedTabId = previousSelectedId
        }
        return didRun
    }

    func executeConfiguredCmuxAction(
        _ action: CmuxResolvedConfigAction,
        context: MainWindowContext,
        preferredWindow: NSWindow? = nil,
        onExecuted: (() -> Void)? = nil,
        onCloudVMCompletion: ((CloudVMActionLauncher.Completion) -> Void)? = nil,
        destination: CloudWorkspaceGroupDestination? = nil
    ) -> Bool {
        switch action.action {
        case .builtIn(let builtIn):
            switch builtIn {
            case .newWorkspace:
                if let vmID = context.tabManager.selectedWorkspace?.cloudVMID, !vmID.isEmpty {
                    let didStart = performNewCloudWorkspaceOnCurrentMachineAction(
                        tabManager: context.tabManager, vmID: vmID, destination: destination
                    )
                    if didStart { onExecuted?() }
                    return didStart
                }
                // Same routing as Cmd+N: on an active mirror workspace the
                // built-in action creates a session on that mirror's host.
                if remoteTmuxController.handleNewWorkspaceRequested(
                    in: context.tabManager,
                    onCreated: onExecuted
                ) {
                    return true
                }
                guard context.tabManager.addWorkspaceIfActive() != nil else { return false }
                onExecuted?()
                return true
            case .newAgentChat: return performConfiguredNewAgentChatAction(context: context, preferredWindow: preferredWindow, onExecuted: onExecuted)
            case .cloudVM:
                let didStart = performCloudVMAction(
                    tabManager: context.tabManager,
                    preferredWindow: resolvedWindow(for: context) ?? preferredWindow,
                    debugSource: "configured.cmux.cloudvm",
                    onCompletion: onCloudVMCompletion
                )
                if didStart { onExecuted?() }
                return didStart
            case .newCloudWorkspace:
                let didStart = performNewCloudWorkspaceOnResolvedMachineAction(
                    tabManager: context.tabManager, preferredWindow: resolvedWindow(for: context) ?? preferredWindow,
                    debugSource: "configured.cmux.newCloudWorkspace",
                    destination: destination
                )
                if didStart { onExecuted?() }
                return didStart
            case .newCloudMachine:
                let didStart = performNewCloudMachineAction(
                    tabManager: context.tabManager,
                    preferredWindow: resolvedWindow(for: context) ?? preferredWindow,
                    debugSource: "configured.cmux.newCloudMachine",
                    destination: destination
                )
                if didStart { onExecuted?() }
                return didStart
            case .mobileConnect:
                let workspace = performMobileConnectWorkspaceAction(
                    tabManager: context.tabManager,
                    preferredWindow: resolvedWindow(for: context),
                    debugSource: "configured.cmux.mobileConnect"
                )
                if workspace != nil { onExecuted?() }
                return workspace != nil
            case .newSimulator: return performConfiguredNewSimulatorAction(context: context, onExecuted: onExecuted)
            case .newTerminal:
                context.tabManager.newSurface()
                onExecuted?()
                return true
            case .newBrowser:
                let previousTabManager = tabManager
                tabManager = context.tabManager
                defer { tabManager = previousTabManager }
                guard openBrowserAndFocusAddressBar(insertAtEnd: true) != nil else {
                    return false
                }
                onExecuted?()
                return true
            case .splitRight:
                if shouldSuppressSplitShortcutForTransientTerminalFocusState(
                    direction: .right,
                    tabManager: context.tabManager
                ) {
                    return true
                }
                let didSplit = performSplitShortcut(
                    direction: .right,
                    preferredWindow: preferredWindow ?? shortcutRoutingActiveWindow
                )
                if didSplit { onExecuted?() }
                return didSplit
            case .splitDown:
                if shouldSuppressSplitShortcutForTransientTerminalFocusState(
                    direction: .down,
                    tabManager: context.tabManager
                ) {
                    return true
                }
                let didSplit = performSplitShortcut(
                    direction: .down,
                    preferredWindow: preferredWindow ?? shortcutRoutingActiveWindow
                )
                if didSplit { onExecuted?() }
                return didSplit
            case .copyWorkingDirectory, .copyProjectRoot, .copyScreen:
                guard let copyAction = builtIn.terminalCopyAction else { return false }
                let workspace = context.tabManager.selectedWorkspace
                // With a browser, editor, or other non-terminal panel focused
                // there is no copy target. Report the action unhandled without
                // a beep: a bound shortcut's keystroke then reaches the focused
                // panel, and the plus and group menus beep on their own.
                guard workspace?.copyActionTerminal(panelId: workspace?.focusedPanelId) != nil else {
                    return false
                }
                // With a terminal focused, the runner beeps when there is
                // nothing to copy. Report the action handled and finish the
                // caller's bookkeeping either way: a bound shortcut is consumed
                // instead of also reaching the terminal after the beep, and the
                // group menu restores its selection in `onExecuted`.
                TerminalCopyActionRunner.run(
                    copyAction,
                    workspace: workspace,
                    panelId: workspace?.focusedPanelId
                )
                onExecuted?()
                return true
            }
        case .command, .text, .agent, .workspaceCommand, .workspace, .setting:
            guard let cmuxConfigStore = context.cmuxConfigStore else {
                return false
            }
            let rawCwd = context.tabManager.selectedWorkspace?.currentDirectory
            let baseCwd = (rawCwd?.isEmpty == false) ? rawCwd!
                : FileManager.default.homeDirectoryForCurrentUser.path
            return CmuxConfigExecutor.execute(
                action: action,
                commands: cmuxConfigStore.loadedCommands,
                commandSourcePaths: cmuxConfigStore.commandSourcePaths,
                tabManager: context.tabManager,
                baseCwd: baseCwd,
                globalConfigPath: cmuxConfigStore.globalConfigPath,
                settingPresets: cmuxConfigStore.settingPresets,
                presentingWindow: preferredWindow,
                onExecuted: onExecuted
            )
        case .actionReference:
            return false
        }
    }

    /// Match a shortcut stroke against an event, handling normal keys.
    func matchShortcutStroke(event: NSEvent, stroke: ShortcutStroke) -> Bool {
        shortcutMatcher.matches(event: event, stroke: stroke)
    }

    private func matchShortcut(event: NSEvent, shortcut: StoredShortcut) -> Bool {
        shortcutMatcher.matches(event: event, shortcut: shortcut)
    }

    fileprivate func shouldRouteGhosttyGotoSplitCycleShortcutToTerminal(_ event: NSEvent) -> Bool {
        matchesGhosttyGotoSplitFallback(event: event, route: .previous)
            || matchesGhosttyGotoSplitFallback(event: event, route: .next)
    }

    private func matchesKeyboardShortcutEvent(
        _ event: NSEvent,
        action: KeyboardShortcutSettings.Action,
        shortcut: StoredShortcut
    ) -> Bool {
        guard !shortcut.isUnbound else { return false }
        if action.usesNumberedDigitMatching {
            return numberedShortcutDigit(event: event, shortcut: shortcut) != nil
        }
        guard !shortcut.hasChord else { return false }
        return matchShortcut(event: event, shortcut: shortcut)
    }

    func shouldSuppressStaleCmuxMenuShortcut(event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        // While a Settings recorder is armed, every keystroke must reach it to be
        // captured — including a remapped-away default like the old ⌘1 the user is
        // trying to record. Suppressing the stale menu shortcut here would consume
        // that keystroke before `RecorderHostButton.performKeyEquivalent` sees it,
        // so stand down for both recorders (issue #5189).
        if KeyboardShortcutRecorderActivity.isAnyRecorderActive || RecorderHostButton.isActivelyRecording {
            return false
        }
        let keyWindow = shortcutRoutingKeyWindow
        if event.window is NSPanel || keyWindow is NSPanel || NSApp.modalWindow != nil || keyWindow?.attachedSheet != nil {
            return false
        }
        let flags = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        guard flags.contains(.command) else { return false }

        let staleDefaultActions = KeyboardShortcutSettings.Action.allCases.filter { action in
            isMenuBackedShortcutAction(action) &&
                matchesKeyboardShortcutEvent(event, action: action, shortcut: action.defaultShortcut)
        }
        guard !staleDefaultActions.isEmpty else { return false }

        for action in staleDefaultActions {
            if currentShortcutMatchesKeyboardShortcutEvent(event, action: action) {
                return false
            }
        }

        if staleDefaultActions.contains(where: isCloseShortcutAction) {
            return true
        }

        for action in KeyboardShortcutSettings.Action.allCases where canCurrentShortcutPreventStaleMenuSuppression(action) {
            if currentShortcutMatchesKeyboardShortcutEvent(event, action: action) {
                return false
            }
        }
        return true
    }

    private func currentShortcutMatchesKeyboardShortcutEvent(
        _ event: NSEvent,
        action: KeyboardShortcutSettings.Action
    ) -> Bool {
        if action.usesNumberedDigitMatching {
            return numberedConfiguredShortcutDigit(event: event, action: action) != nil
        }
        return matchConfiguredShortcut(event: event, action: action)
    }

    private func preferredMatchingShortcutAction(
        event: NSEvent,
        actions: [KeyboardShortcutSettings.Action]
    ) -> KeyboardShortcutSettings.Action? {
        let matchingActions = actions.filter {
            matchConfiguredShortcut(event: event, action: $0)
        }
        return matchingActions.first {
            KeyboardShortcutSettings.hasExplicitShortcutOverride(for: $0)
        } ?? matchingActions.first
    }

    private func explicitShortcutOverrideShouldPreemptImplicitDefault(
        event: NSEvent,
        matchedAction: KeyboardShortcutSettings.Action,
        actionFamily: [KeyboardShortcutSettings.Action]
    ) -> Bool {
        guard !KeyboardShortcutSettings.hasExplicitShortcutOverride(for: matchedAction) else {
            return false
        }
        return KeyboardShortcutSettings.Action.allCases.contains { action in
            guard !actionFamily.contains(action),
                  KeyboardShortcutSettings.hasExplicitShortcutOverride(for: action) else {
                return false
            }
            return matchConfiguredShortcut(event: event, action: action)
        }
    }

    private func canCurrentShortcutPreventStaleMenuSuppression(_ action: KeyboardShortcutSettings.Action) -> Bool {
        action != .fileExplorerOpenSelection && action != .fileExplorerOpenSelectionFinderAlias
    }

    private func isCloseShortcutAction(_ action: KeyboardShortcutSettings.Action) -> Bool {
        switch action {
        case .closeTab, .closeWorkspace, .closeWindow:
            return true
        default:
            return false
        }
    }

    private func numberedShortcutDigit(event: NSEvent, stroke: ShortcutStroke) -> Int? {
        shortcutMatcher.numberedDigit(event: event, stroke: stroke)
    }

    private func numberedShortcutDigit(event: NSEvent, shortcut: StoredShortcut) -> Int? {
        shortcutMatcher.numberedDigit(event: event, shortcut: shortcut)
    }

    private func eventCouldMatchNumberedShortcutDigit(_ event: NSEvent) -> Bool {
        shortcutMatcher.eventCouldMatchNumberedDigit(event)
    }

    func matchTabShortcut(event: NSEvent, shortcut: StoredShortcut) -> Bool {
        shortcutMatcher.matchesTab(event: event, shortcut: shortcut)
    }

    func matchDirectionalShortcut(
        event: NSEvent,
        shortcut: StoredShortcut,
        arrowGlyph: String,
        arrowKeyCode: UInt16
    ) -> Bool {
        shortcutMatcher.matchesDirectional(
            event: event,
            shortcut: shortcut,
            arrowGlyph: arrowGlyph,
            arrowKeyCode: arrowKeyCode
        )
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        // User-initiated update checks are always allowed; other items are unconditionally valid
        // (this preserves the prior UpdateController.validateMenuItem behavior).
        true
    }

    private func configureUserNotifications() {
        notificationDelivery.configureUserNotifications(delegate: self)
    }

    private func disableNativeTabbingShortcut() {
        guard let menu = NSApp.mainMenu else { return }
        disableMenuItemShortcut(in: menu, action: #selector(NSWindow.toggleTabBar(_:)))
    }

    private func disableMenuItemShortcut(in menu: NSMenu, action: Selector) {
        for item in menu.items {
            if item.action == action {
                item.keyEquivalent = ""
                item.keyEquivalentModifierMask = []
                item.isEnabled = false
            }
            if let submenu = item.submenu {
                disableMenuItemShortcut(in: submenu, action: action)
            }
        }
    }

    private func ensureApplicationIcon() {
        let mode = AppIconSettings.resolvedMode()
        AppIconSettings.applyIcon(mode)
    }

    private func scheduleLaunchServicesBundleRegistration(
        bundleURL: URL = Bundle.main.bundleURL.standardizedFileURL,
        scheduler: @escaping (@escaping @Sendable () -> Void) -> Void = AppDelegate.enqueueLaunchServicesRegistrationWork,
        register: @escaping (CFURL) -> OSStatus = { url in
            LSRegisterURL(url, true)
        },
        breadcrumb: @escaping (_ message: String, _ data: [String: Any]) -> Void = { message, data in
            sentryBreadcrumb(message, category: "startup", data: data)
        }
    ) {
        let normalizedURL = bundleURL.standardizedFileURL
        breadcrumb("launchservices.register.schedule", [
            "bundlePath": normalizedURL.path
        ])

        scheduler {
            let startedAt = CFAbsoluteTimeGetCurrent()
            let registerStatus = register(normalizedURL as CFURL)
            let durationMs = Int(((CFAbsoluteTimeGetCurrent() - startedAt) * 1000).rounded())

            breadcrumb("launchservices.register.complete", [
                "bundlePath": normalizedURL.path,
                "status": Int(registerStatus),
                "durationMs": durationMs
            ])

            if registerStatus != noErr {
                NSLog("LaunchServices registration failed (status: \(registerStatus)) for \(normalizedURL.path)")
            }
        }
    }

#if DEBUG
    func scheduleLaunchServicesBundleRegistrationForTesting(
        bundleURL: URL,
        scheduler: @escaping (@escaping @Sendable () -> Void) -> Void,
        register: @escaping (CFURL) -> OSStatus,
        breadcrumb: @escaping (_ message: String, _ data: [String: Any]) -> Void = { _, _ in }
    ) {
        scheduleLaunchServicesBundleRegistration(
            bundleURL: bundleURL,
            scheduler: scheduler,
            register: register,
            breadcrumb: breadcrumb
        )
    }
#endif

    private func enforceSingleInstance() {
        guard let bundleId = Bundle.main.bundleIdentifier else {
            StartupBreadcrumbLog.append("singleInstance.enforce.skip", fields: ["reason": "missingBundleId"])
            return
        }
        let currentPid = ProcessInfo.processInfo.processIdentifier
        let environment = ProcessInfo.processInfo.environment
        var quitRequestedPids: [String] = []

        for app in NSRunningApplication.runningApplications(withBundleIdentifier: bundleId) {
            guard app.processIdentifier != currentPid else { continue }
            guard Self.isDuplicateApplicationExecutable(
                app.executableURL,
                mainExecutableURL: Self.bundleExecutableURL(of: app)
            ) else { continue }
            switch SingleInstanceConflictPolicy(environment: environment).action(
                currentBundleURL: Bundle.main.bundleURL,
                existingBundleURL: app.bundleURL
            ) {
            case .yieldToExisting:
                // Another bundle sharing this id (a local Release build, a
                // tool-launched copy) must not kill the user's running app.
                // Exit without a session save: both share the snapshot file.
                StartupBreadcrumbLog.append(
                    "singleInstance.enforce.yield",
                    fields: [
                        "bundleIdentifier": bundleId,
                        "existingPid": String(app.processIdentifier),
                        "existingBundlePath": app.bundleURL?.path ?? "nil"
                    ]
                )
                NSLog(
                    "cmux: another instance with bundle id %@ is running from %@; exiting instead of replacing it (set %@=1 to replace)",
                    bundleId,
                    app.bundleURL?.path ?? "an unknown path",
                    SingleInstanceConflictPolicy.allowReplacingEnvironmentKey
                )
                app.activate(options: [.activateAllWindows])
                // _exit: skip atexit handlers and static teardown while
                // Ghostty and Sentry threads are still running.
                _exit(0)
            case .replaceExisting:
                quitRequestedPids.append(String(app.processIdentifier))
                // Graceful quit first so the older instance saves its session;
                // force only if it is still running after the timeout.
                app.terminate()
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + SingleInstanceConflictPolicy.gracefulTerminationTimeout
                ) {
                    if !app.isTerminated {
                        _ = app.forceTerminate()
                    }
                }
            }
        }
        StartupBreadcrumbLog.append(
            "singleInstance.enforce.complete",
            fields: [
                "bundleIdentifier": bundleId,
                "currentPid": String(currentPid),
                "quitRequestedPids": quitRequestedPids.joined(separator: ",")
            ]
        )
    }

    /// The main executable of the bundle `app` was registered with, if any.
    /// A helper that inherits cmux's bundle identifier runs some other
    /// executable, so comparing against this rejects it without also
    /// rejecting a cmux launched from a different bundle path.
    nonisolated private static func bundleExecutableURL(of app: NSRunningApplication) -> URL? {
        app.bundleURL.flatMap { Bundle(url: $0)?.executableURL }
    }

    /// Rejects helpers that inherit the application bundle identifier.
    nonisolated static func isDuplicateApplicationExecutable(
        _ executableURL: URL?,
        mainExecutableURL: URL?
    ) -> Bool {
        guard let executableURL, let mainExecutableURL else { return false }
        return executableURL.standardizedFileURL.resolvingSymlinksInPath() ==
            mainExecutableURL.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func observeDuplicateLaunches() {
        guard let bundleId = Bundle.main.bundleIdentifier else {
            StartupBreadcrumbLog.append("singleInstance.observe.skip", fields: ["reason": "missingBundleId"])
            return
        }
        let currentPid = ProcessInfo.processInfo.processIdentifier
        StartupBreadcrumbLog.append(
            "singleInstance.observe.install",
            fields: [
                "bundleIdentifier": bundleId,
                "currentPid": String(currentPid)
            ]
        )

        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didLaunchApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard self != nil else { return }
            guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            guard app.bundleIdentifier == bundleId, app.processIdentifier != currentPid else { return }
            guard Self.isDuplicateApplicationExecutable(
                app.executableURL,
                mainExecutableURL: Self.bundleExecutableURL(of: app)
            ) else {
                return
            }
            // Leave same-bundle launches to the incoming process. It yields to
            // this instance by default and can replace it only with the
            // explicit reload override.
            if let launchedBundleURL = app.bundleURL,
               SingleInstanceConflictPolicy.isSameBundle(launchedBundleURL, Bundle.main.bundleURL) {
                StartupBreadcrumbLog.append(
                    "singleInstance.observe.sameBundleLaunch",
                    fields: ["duplicatePid": String(app.processIdentifier)]
                )
                return
            }

            StartupBreadcrumbLog.append(
                "singleInstance.observe.terminateDuplicate",
                fields: [
                    "duplicatePid": String(app.processIdentifier),
                    "duplicateBundleIdentifier": app.bundleIdentifier ?? "nil"
                ]
            )
            app.terminate()
            if !app.isTerminated {
                _ = app.forceTerminate()
            }
            NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor [weak self] in
            await self?.notificationDelivery.handleNotificationResponse(response)
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        Task { @MainActor [weak self] in
            completionHandler(self?.foregroundPresentationOptions(for: notification.request.content) ?? [])
        }
    }

    /// Foreground presentation for a delivered banner. A banner whose pane became
    /// focused after it was scheduled presents without sound.
    func foregroundPresentationOptions(for content: UNNotificationContent) -> UNNotificationPresentationOptions {
        let keepsSoundQuiet = notificationStore?.keepsPresentedNotificationQuiet(
            userInfo: content.userInfo
        ) ?? false
        let options = notificationDelivery.presentationOptions(
            for: content,
            keepsSoundQuiet: keepsSoundQuiet
        )
#if DEBUG
        cmuxDebugLog(
            "notification.present hasSound=\(content.sound != nil ? 1 : 0) keepsSoundQuiet=\(keepsSoundQuiet ? 1 : 0) sound=\(options.contains(.sound) ? 1 : 0)"
        )
#endif
        return options
    }

    /// Installs window focus routing and returns the registrations to its lifecycle owner.
    @discardableResult
    func installMainWindowKeyObserver() -> [NSObjectProtocol] {
        guard windowKeyObservers.isEmpty else { return windowKeyObservers }
        let center = NotificationCenter.default
        windowKeyObservers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleCmuxWindowBecameKey(note)
            }
        })
        windowKeyObservers.append(center.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                self?.handleCmuxWindowResignedKey(note)
            }
        })
        return windowKeyObservers
    }

    private func installBrowserAddressBarFocusObservers() {
        guard browserAddressBarFocusObserver == nil,
              browserAddressBarBlurObserver == nil,
              browserWebViewFirstResponderObserver == nil else { return }

        browserAddressBarFocusObserver = NotificationCenter.default.addObserver(
            forName: .browserDidFocusAddressBar,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let panelId = notification.object as? UUID else { return }
            self.browserPanel(for: panelId)?.beginSuppressWebViewFocusForAddressBar()
            self.browserAddressBarFocusedPanelId = panelId
            self.stopBrowserOmnibarSelectionRepeat()
#if DEBUG
            cmuxDebugLog("addressBar FOCUS panelId=\(panelId.uuidString.prefix(8))")
#endif
        }

        browserAddressBarBlurObserver = NotificationCenter.default.addObserver(
            forName: .browserDidBlurAddressBar,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let panelId = notification.object as? UUID else { return }
            self.browserPanel(for: panelId)?.endSuppressWebViewFocusForAddressBar()
            if self.browserAddressBarFocusedPanelId == panelId {
                self.browserAddressBarFocusedPanelId = nil
                self.stopBrowserOmnibarSelectionRepeat()
#if DEBUG
                cmuxDebugLog("addressBar BLUR panelId=\(panelId.uuidString.prefix(8))")
#endif
            }
        }

        browserWebViewFirstResponderObserver = NotificationCenter.default.addObserver(
            forName: .browserDidBecomeFirstResponderWebView,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            Task { @MainActor [weak self] in
                self?.handleBrowserWebViewFirstResponderNotification(notification)
            }
        }
    }

    @MainActor
    private func handleBrowserWebViewFirstResponderNotification(_ notification: Notification) {
        guard let webView = notification.object as? CmuxWebView,
              let panel = browserPanelOwning(webView) else { return }
        let pointerInitiatedKey = BrowserFirstResponderNotificationUserInfoKey.pointerInitiated
        let pointerInitiated = notification.userInfo?[pointerInitiatedKey] as? Bool ?? false

        if let trackedPanelId = browserAddressBarFocusedPanelId,
           trackedPanelId != panel.id,
           let trackedPanel = browserPanel(for: trackedPanelId),
           !shouldPreserveBrowserAddressBarTracking(
               for: trackedPanel,
               trackedPanelMatchesWebView: false,
               pointerInitiatedWebFocus: pointerInitiated,
               in: trackedPanel.webView.window
           ) {
            trackedPanel.endSuppressWebViewFocusForAddressBar()
            browserAddressBarFocusedPanelId = nil
            stopBrowserOmnibarSelectionRepeat()
#if DEBUG
            cmuxDebugLog(
                "addressBar CLEAR panelId=\(trackedPanelId.uuidString.prefix(8)) " +
                "reason=stale_other_panel_webViewFirstResponder"
            )
#endif
        }

        guard !shouldPreserveBrowserAddressBarTracking(
            for: panel,
            trackedPanelMatchesWebView: panel.webView === webView,
            pointerInitiatedWebFocus: pointerInitiated,
            in: webView.window
        ) else {
#if DEBUG
            cmuxDebugLog(
                "addressBar CLEAR panelId=\(panel.id.uuidString.prefix(8)) " +
                "reason=skip_preserve_omnibar_handoff pointer=\(pointerInitiated ? 1 : 0)"
            )
#endif
            return
        }
        panel.endSuppressWebViewFocusForAddressBar()
        if browserAddressBarFocusedPanelId == panel.id {
            browserAddressBarFocusedPanelId = nil
            stopBrowserOmnibarSelectionRepeat()
#if DEBUG
            cmuxDebugLog(
                "addressBar CLEAR panelId=\(panel.id.uuidString.prefix(8)) " +
                "reason=webViewFirstResponder"
            )
#endif
        }
    }

    func browserFindBarIsVisible(for webView: CmuxWebView) -> Bool {
        browserPanelOwning(webView)?.searchState != nil
    }

    func isBrowserFocusModeActive(for webView: CmuxWebView) -> Bool {
        browserPanelOwning(webView)?.isBrowserFocusModeActive == true
    }

    private func isWebViewFocused(_ panel: BrowserPanel) -> Bool {
        guard let window = panel.webView.window else { return false }
        guard let fr = window.firstResponder as? NSView else { return false }
        return fr.isDescendant(of: panel.webView)
    }

    private func browserFocusModePanelForShortcutEvent(_ event: NSEvent) -> BrowserPanel? {
        // Resolve the panel from the web view that owns the responder chain (the
        // same resolver every other browser shortcut uses), not the selected pane:
        // context-menu / web-view-focus entrypoints can focus a WKWebView without
        // updating focusedPanelId. Then confirm that web view actually holds focus,
        // so the bypass stops once focus moves to the sidebar/terminal (where the
        // page can't run the double-Escape exit anyway and cmux shortcuts must work).
        guard let panel = shortcutEventBrowserPanel(event),
              panel.isBrowserFocusModeActive,
              isWebViewFocused(panel) else {
            return nil
        }
        return panel
    }

    func handleBrowserFocusModeKeyEvent(
        _ event: NSEvent,
        webView: CmuxWebView,
        source: String
    ) -> BrowserFocusModeKeyDecision {
        browserPanelOwning(webView)?.handleBrowserFocusModeKeyEvent(event, reason: source) ?? .inactive
    }

    func browserFocusModeContextMenuState(for webView: CmuxWebView) -> (isActive: Bool, canToggle: Bool) {
        guard let panel = browserPanelOwning(webView) else {
            return (isActive: false, canToggle: false)
        }
        return (isActive: panel.isBrowserFocusModeActive, canToggle: panel.canToggleBrowserFocusMode)
    }

    @discardableResult
    func toggleBrowserFocusModeFromContextMenu(for webView: CmuxWebView) -> Bool {
        guard let panel = browserPanelOwning(webView) else { return false }
        return panel.toggleBrowserFocusMode(reason: "contextMenu", focusWebView: true)
    }

    private func shouldLetFocusedBrowserOwnFindShortcut(_ event: NSEvent) -> Bool {
        let shortcutWindow = resolvedShortcutEventWindow(event) ?? shortcutRoutingActiveWindow
        let shortcutResponder = shortcutWindow?.firstResponder
        let owningWebView = tabManager?.focusedBrowserPanel?.webView as? CmuxWebView
        guard let owningWebView else { return false }
        return shouldRouteBrowserFindCommandEquivalentThroughWebContentFirst(
            event,
            responder: shortcutResponder,
            owningWebView: owningWebView
        )
    }

    private func browserPanelOwning(_ webView: CmuxWebView) -> BrowserPanel? {
        browserPanel(owning: webView)
    }

    private func activateMainWindowContext(_ context: MainWindowContext?) {
        let priorOwner = tabManager
        guard let context else {
            tabManager = nil
            sidebarState = nil
            sidebarSelectionState = nil
            fileExplorerState = nil
            TerminalController.shared.setActiveTabManager(nil)
            if let priorOwner {
                finalizeRejectedMainWindowRegistrationIfUnowned(priorOwner)
            }
            return
        }
        tabManager = context.tabManager
        sidebarState = context.sidebarState
        sidebarSelectionState = context.sidebarSelectionState
        fileExplorerState = context.fileExplorerState
        TerminalController.shared.setActiveTabManager(context.tabManager)
        if let priorOwner, priorOwner !== context.tabManager {
            finalizeRejectedMainWindowRegistrationIfUnowned(priorOwner)
        }
    }

    func setActiveMainWindow(_ window: NSWindow) {
        guard let context = senderRelativeMainWindowContext(for: window) else { return }
#if DEBUG
        let beforeManagerToken = debugManagerToken(tabManager)
#endif
        activateMainWindowContext(context)
#if DEBUG
        cmuxDebugLog(
            "mainWindow.active window={\(debugWindowToken(window))} context={\(debugContextToken(context))} beforeMgr=\(beforeManagerToken) afterMgr=\(debugManagerToken(tabManager)) \(debugShortcutRouteSnapshot())"
        )
#endif
    }

    private func handleMainTerminalWindowShouldClose(
        _ candidateWindow: NSWindow,
        onCancel: (() -> Void)?
    ) -> Bool {
        let closeAlreadyConfirmed = isMainWindowClosePreconfirmed(candidateWindow)
#if DEBUG
        mainWindowShouldCloseObserverForTesting?(candidateWindow, closeAlreadyConfirmed)
#endif
        // XCTest has no UI for the warn-before-quit dialog and would either block
        // on runModal or have NSApp.terminate kill the test process.
        if isRunningUnderXCTest(ProcessInfo.processInfo.environment) { return true }
        guard !isTerminatingApp else { return true }

        // AppKit may deliver windowShouldClose again after the close has already
        // committed and the exact window has relinquished its route. Never let
        // that stale callback stand in for the surviving owner.
        guard !hasCommittedMainWindowClose(candidateWindow) else { return true }

        let authoritativeRoutes = mainWindowSessionPersistenceRoutes()
        guard authoritativeRoutes.count == 1,
              authoritativeRoutes[0].window === candidateWindow else {
            return true
        }

        // The user already accepted a close dialog for this window, so that
        // answer covers the quit it turns into. Asking again would show two
        // dialogs for one action.
        if closeAlreadyConfirmed {
            isQuitWarningConfirmed = true
            Self.requestApplicationTermination()
            return false
        }

        // Use the same quit policy as Cmd+Q and app termination. When the
        // policy shows the dialog, Cancel still restores the exited shell.
        _ = handleQuitShortcutWarning(onCancel: onCancel)
        return false
    }

    private func handleMainTerminalWindowCloseRequest(
        _ candidateWindow: NSWindow,
        windowId: UUID,
        onCancel: (() -> Void)?
    ) -> Bool {
        let cancellationAction: (() -> Void)? = onCancel.map { action in
            { [weak self] in
                self?.handleCancelledMainTerminalWindowClose(windowId: windowId)
                action()
            }
        }
        let shouldClose = handleMainTerminalWindowShouldClose(
            candidateWindow,
            onCancel: cancellationAction
        )
        if !shouldClose, onCancel == nil {
            handleCancelledMainTerminalWindowClose(windowId: windowId)
        }
        return shouldClose
    }

    private func handleCancelledMainTerminalWindowClose(windowId: UUID) {
        closedWindowHistorySuppressedWindowIds.remove(windowId)
        // A cancelled close must not leave an explicit kill-on-close marker for
        // a later window or app close. A confirmed quit keeps the marker so
        // applicationWillTerminate kills the remote session before exit.
        if !isTerminatingApp {
            remoteTmuxController.consumeKillSessionsOnWindowClose(windowId: windowId)
        }
    }

    func unregisterMainWindow(_ window: NSWindow) {
        _ = commitMainWindowClose(window)
    }

    func hasCommittedMainWindowClose(_ window: NSWindow) -> Bool {
        mainWindowVisibilityController.hasCommittedClose(for: window)
    }

    @discardableResult
    func commitMainWindowClose(_ window: NSWindow) -> Bool {
        // Tombstone the exact AppKit identity before touching route state. A
        // stale duplicate carrying the same identifier must never close the
        // surviving owner.
        mainWindowVisibilityController.commitClose(window)
        if let context = mainWindowContext(forExactWindowIdentity: window) {
            return commitMainWindowClose(context: context, window: window)
        }
        guard let windowId = mainWindowId(from: window),
              let route = recoverableMainWindowRoute(windowId: windowId),
              route.window === window,
              NSApp.windows.contains(where: { $0 === window }),
              let manager = route.tabManager else {
            return false
        }
        return commitMainWindowClose(
            windowId: windowId,
            tabManager: manager,
            context: nil,
            window: window
        )
    }

    @discardableResult
    private func commitMainWindowClose(
        context: MainWindowContext,
        window: NSWindow?
    ) -> Bool {
        commitMainWindowClose(
            windowId: context.windowId,
            tabManager: context.tabManager,
            context: context,
            window: window
        )
    }

    @discardableResult
    private func commitMainWindowClose(
        windowId: UUID,
        tabManager closingTabManager: TabManager,
        context: MainWindowContext?,
        window: NSWindow?
    ) -> Bool {
        let recoverableRoute: RecoverableMainWindowRoute?
        if let context {
            guard mainWindowContexts.values.contains(where: { $0 === context }) else {
                return false
            }
            recoverableRoute = nil
        } else {
            guard let route = recoverableMainWindowRoute(windowId: windowId),
                  route.tabManager === closingTabManager else {
                return false
            }
            recoverableRoute = route
        }

        if let window {
            let frame = window.frame
            lastCascadePoint = NSPoint(x: frame.minX, y: frame.maxY)
        }
        let restorableAgentIndex =
            SharedLiveAgentIndex.shared.currentIndexSchedulingRefresh() ?? .empty
        let closingWindowIsCrashDiagnostic: Bool
        if let context {
            closingWindowIsCrashDiagnostic = closeWindowSnapshotPruningCrashDiagnostics(
                for: context,
                includeScrollback: false,
                restorableAgentIndex: restorableAgentIndex
            ).isCrashDiagnostic
        } else if let recoverableRoute,
                  let sidebarSnapshot = sessionSidebarSnapshot(for: recoverableRoute) {
            closingWindowIsCrashDiagnostic = closeWindowSnapshotPruningCrashDiagnostics(
                windowId: windowId,
                tabManager: closingTabManager,
                window: window,
                sidebarSnapshot: sidebarSnapshot,
                includeScrollback: false,
                restorableAgentIndex: restorableAgentIndex
            ).isCrashDiagnostic
        } else {
            closingWindowIsCrashDiagnostic = false
        }

        if !closingWindowIsCrashDiagnostic {
            if let context {
                recordClosedWindowHistoryIfNeeded(for: context)
            } else if let recoverableRoute,
                      let sidebarSnapshot = sessionSidebarSnapshot(for: recoverableRoute) {
                recordClosedWindowHistoryIfNeeded(
                    windowId: windowId,
                    tabManager: closingTabManager,
                    window: window,
                    sidebarSnapshot: sidebarSnapshot
                )
            }
        } else {
            closedWindowHistorySuppressedWindowIds.remove(windowId)
        }

        if !isTerminatingApp, let window {
            captureWindowConfigFrame(window, reason: "windowClose")
            persistWindowGeometry(from: window)
        }
        if let context {
            if let exactWindow = window ?? context.window {
                guard unregisterMainWindowContext(for: exactWindow) != nil else {
                    return false
                }
            } else {
                // A context can outlive its AppKit window during SwiftUI scene
                // replacement. Move it through the coordinator's orphan phase
                // so the same authoritative close path can retire it.
                saveWorkspaceActionTasks.removeValue(forKey: windowId)?.cancel()
                guard transitionMainWindowContextToOrphaned(context),
                      let route = recoverableMainWindowRoute(windowId: windowId),
                      route.tabManager === closingTabManager else {
                    return false
                }
                forgetRecoverableMainWindowRoute(windowId: windowId)
                notifyMainWindowContextsDidChange()
            }
        } else {
            forgetRecoverableMainWindowRoute(windowId: windowId)
            notifyMainWindowContextsDidChange()
        }

        let closingWorkspaces = Array(closingTabManager.tabs)
        let closingWorkspaceIds = closingWorkspaces.map(\.id)
        if remoteTmuxController.consumeKillSessionsOnWindowClose(windowId: windowId) {
            for workspace in closingWorkspaces where workspace.isRemoteTmuxMirror {
                remoteTmuxController.handleWorkspaceClosed(workspaceId: workspace.id)
            }
        }
        remoteTmuxController.handleWindowWorkspacesClosed(workspaceIds: closingWorkspaceIds)
        closingTabManager.finalizeAllWorkspacesForWindowClose()
        closingTabManager.window = nil
        windowConfigFrames.removeValue(forKey: windowId)
        publishCmuxWindowLifecycle(name: "window.closed", windowId: windowId, origin: "appkit_close")
        commandPaletteWindowStore.removeWindow(windowId)
        if let store = notificationStore {
            store.clearNotifications(forTabId: windowId)
            for tab in closingWorkspaces {
                store.clearNotifications(forTabId: tab.id)
            }
        }

        let closingManagerOwnsCallerRouting =
            tabManager === closingTabManager
            || TerminalController.shared.activeTabManagerForCallerNotification() === closingTabManager
        if closingManagerOwnsCallerRouting {
            let nextContext: MainWindowContext? = {
                if let keyWindow = shortcutRoutingKeyWindow,
                   let ctx = contextForMainTerminalWindow(keyWindow, reindex: false) {
                    return ctx
                }
                return mainWindowContexts.values.first
            }()
            activateMainWindowContext(nextContext)
        }

        retireRecoverableMainWindowRoutesWithoutRegisteredTerminalSurfaces(
            reason: "window.finalization"
        )
        if Self.shouldPersistSnapshotOnWindowUnregister(isTerminatingApp: isTerminatingApp) {
            saveSessionSnapshotAfterLoadingProcessDetectedIndexes(
                includeScrollback: false,
                removeWhenEmpty: closingWindowIsCrashDiagnostic,
                preserveManualRestoreBackupOnMissingPrimary: closingWindowIsCrashDiagnostic
            )
        }
        return true
    }

    private func closeWindowSnapshotPruningCrashDiagnostics(
        for route: MainWindowRouteSnapshot,
        includeScrollback: Bool,
        restorableAgentIndex: RestorableAgentSessionIndex
    ) -> (snapshot: SessionWindowSnapshot?, isCrashDiagnostic: Bool) {
        let windowSnapshot = sessionWindowSnapshot(
            for: route,
            includeScrollback: includeScrollback,
            restorableAgentIndex: restorableAgentIndex
        )
        let pruned = SessionPersistencePolicy.pruningCmuxCrashDiagnosticWindows(
            from: AppSessionSnapshot(
                version: SessionSnapshotSchema.currentVersion,
                createdAt: Date().timeIntervalSince1970,
                windows: [windowSnapshot]
            )
        )
        return (
            pruned.snapshot?.windows.first,
            pruned.removedAny && pruned.snapshot == nil
        )
    }

    private func closeWindowSnapshotPruningCrashDiagnostics(
        for context: MainWindowContext,
        includeScrollback: Bool,
        restorableAgentIndex: RestorableAgentSessionIndex
    ) -> (snapshot: SessionWindowSnapshot?, isCrashDiagnostic: Bool) {
        closeWindowSnapshotPruningCrashDiagnostics(
            windowId: context.windowId,
            tabManager: context.tabManager,
            window: context.window ?? windowForMainWindowId(context.windowId),
            sidebarSnapshot: sessionSidebarSnapshot(for: context),
            includeScrollback: includeScrollback,
            restorableAgentIndex: restorableAgentIndex
        )
    }

    private func closeWindowSnapshotPruningCrashDiagnostics(
        windowId: UUID,
        tabManager: TabManager,
        window: NSWindow?,
        sidebarSnapshot: SessionSidebarSnapshot,
        includeScrollback: Bool,
        restorableAgentIndex: RestorableAgentSessionIndex
    ) -> (snapshot: SessionWindowSnapshot?, isCrashDiagnostic: Bool) {
        let windowSnapshot = sessionWindowSnapshot(
            windowId: windowId,
            tabManager: tabManager,
            window: window,
            sidebarSnapshot: sidebarSnapshot,
            includeScrollback: includeScrollback,
            restorableAgentIndex: restorableAgentIndex
        )
        let pruned = SessionPersistencePolicy.pruningCmuxCrashDiagnosticWindows(
            from: AppSessionSnapshot(
                version: SessionSnapshotSchema.currentVersion,
                createdAt: Date().timeIntervalSince1970,
                windows: [windowSnapshot]
            )
        )
        return (
            pruned.snapshot?.windows.first,
            pruned.removedAny && pruned.snapshot == nil
        )
    }

    private func recordClosedWindowHistoryIfNeeded(for route: MainWindowRouteSnapshot) {
        let shouldSuppressClosedWindowHistory = closedWindowHistorySuppressedWindowIds.remove(route.windowId) != nil
        guard !shouldSuppressClosedWindowHistory,
              !isTerminatingApp,
              !isApplyingSessionRestore else {
            return
        }
        let restorableAgentIndex = SharedLiveAgentIndex.shared.currentIndexSchedulingRefresh()
            ?? RestorableAgentSessionIndex.load()
        guard let snapshot = closeWindowSnapshotPruningCrashDiagnostics(
            for: route,
            includeScrollback: true,
            restorableAgentIndex: restorableAgentIndex
        ).snapshot else {
            return
        }
        guard !snapshot.tabManager.workspaces.isEmpty else {
            return
        }
        ClosedItemHistoryStore.shared.push(.window(ClosedWindowHistoryEntry(
            windowId: route.windowId,
            snapshot: snapshot,
            workspaceIds: snapshot.tabManager.workspaces.compactMap(\.workspaceId)
        )))
    }

    private func recordClosedWindowHistoryIfNeeded(for context: MainWindowContext) {
        recordClosedWindowHistoryIfNeeded(
            windowId: context.windowId,
            tabManager: context.tabManager,
            window: context.window ?? windowForMainWindowId(context.windowId),
            sidebarSnapshot: sessionSidebarSnapshot(for: context)
        )
    }

    private func recordClosedWindowHistoryIfNeeded(
        windowId: UUID,
        tabManager: TabManager,
        window: NSWindow?,
        sidebarSnapshot: SessionSidebarSnapshot
    ) {
        let shouldSuppressClosedWindowHistory = closedWindowHistorySuppressedWindowIds.remove(windowId) != nil
        guard !shouldSuppressClosedWindowHistory,
              !isTerminatingApp,
              !isApplyingSessionRestore else {
            return
        }
        let restorableAgentIndex = SharedLiveAgentIndex.shared.currentIndexSchedulingRefresh()
            ?? RestorableAgentSessionIndex.load()
        guard let snapshot = closeWindowSnapshotPruningCrashDiagnostics(
            windowId: windowId,
            tabManager: tabManager,
            window: window,
            sidebarSnapshot: sidebarSnapshot,
            includeScrollback: true,
            restorableAgentIndex: restorableAgentIndex
        ).snapshot else {
            return
        }
        guard !snapshot.tabManager.workspaces.isEmpty else { return }
        ClosedItemHistoryStore.shared.push(.window(ClosedWindowHistoryEntry(
            windowId: windowId,
            snapshot: snapshot,
            workspaceIds: snapshot.tabManager.workspaces.compactMap(\.workspaceId)
        )))
    }

#if DEBUG
    func suppressClosedWindowHistoryForTesting(windowId: UUID) {
        closedWindowHistorySuppressedWindowIds.insert(windowId)
    }

    func recordClosedWindowHistoryForTesting(windowId: UUID) {
        guard let context = mainWindowContexts.values.first(where: { $0.windowId == windowId }) else { return }
        recordClosedWindowHistoryIfNeeded(for: registeredMainWindowRouteSnapshot(for: context))
    }

    func isClosedWindowHistorySuppressedForTesting(windowId: UUID) -> Bool {
        closedWindowHistorySuppressedWindowIds.contains(windowId)
    }
#endif

    func isMainTerminalWindow(_ window: NSWindow) -> Bool {
        if mainWindowContexts[ObjectIdentifier(window)] != nil {
            return true
        }
        guard let raw = window.identifier?.rawValue else { return false }
        return raw == "cmux.main" || raw.hasPrefix("cmux.main.")
    }

    private func workspaceForMainActor(tabId: UUID) -> Workspace? {
        tabManagerFor(tabId: tabId)?.tabs.first(where: { $0.id == tabId })
    }

    /// Returns the `Workspace` that owns `tabId`, if any.
    @MainActor
    func workspaceFor(tabId: UUID) -> Workspace? {
        workspaceForMainActor(tabId: tabId)
    }

    func closeMainWindowContainingTabId(
        _ tabId: UUID,
        recordHistory: Bool = true,
        closeAlreadyConfirmed: Bool = false,
        onCancelled: (() -> Void)? = nil
    ) {
#if DEBUG
        closeMainWindowContainingTabIdObserverForTesting?(tabId, recordHistory)
#endif
        func closeOwnedRoute(
            windowId: UUID,
            exactWindow: NSWindow?,
            commitWindowlessClose: () -> Bool
        ) {
            if !recordHistory {
                closedWindowHistorySuppressedWindowIds.insert(windowId)
            }
            if let exactWindow,
               NSApp.windows.contains(where: { $0 === exactWindow }) {
                var vetoed = false
                withPreconfirmedMainWindowClose(closeAlreadyConfirmed ? exactWindow : nil) {
                    if let onCancelled,
                       !handleMainTerminalWindowCloseRequest(
                           exactWindow,
                           windowId: windowId,
                           onCancel: onCancelled
                       ) {
                        vetoed = true
                        return
                    }
                    exactWindow.performClose(nil)
                }
                if vetoed { return }
                if !recordHistory,
                   !hasCommittedMainWindowClose(exactWindow) {
                    closedWindowHistorySuppressedWindowIds.remove(windowId)
                }
                return
            }
            let didCommit = commitWindowlessClose()
            if !didCommit, !recordHistory {
                closedWindowHistorySuppressedWindowIds.remove(windowId)
            }
        }

        if let context = contextContainingTabId(tabId) {
            closeOwnedRoute(
                windowId: context.windowId,
                exactWindow: context.window,
                commitWindowlessClose: {
                    commitMainWindowClose(context: context, window: nil)
                }
            )
            return
        }
        guard let route = recoverableMainWindowRouteContainingTabId(tabId),
              let manager = route.tabManager else {
            return
        }
        closeOwnedRoute(
            windowId: route.windowId,
            exactWindow: route.window,
            commitWindowlessClose: {
                commitMainWindowClose(
                    windowId: route.windowId,
                    tabManager: manager,
                    context: nil,
                    window: nil
                )
            }
        )
    }

    @discardableResult
    @MainActor
    func openTerminalNotification(_ notification: TerminalNotification) -> Bool {
        notificationNavigation.openNotification(
            notification.notificationNavigationSnapshot
        )
    }
    /// Performs a notification click action. Forwards to the shared
    /// `NotificationClickPerformer` (which owns the tilde-expansion and
    /// file-vs-directory reveal logic); `AppDelegate` only supplies the
    /// `NSWorkspace`/`FileManager` side effect through `FinderRevealing`. Both
    /// the navigation coordinator and the `UNUserNotificationCenter` delegate
    /// path reach reveal-in-Finder through this one performer.
    @discardableResult
    @MainActor
    func performTerminalNotificationClickAction(_ action: TerminalNotificationClickAction) -> Bool {
        notificationClickPerformer.perform(action.notificationNavigationAction)
    }

#if DEBUG
    func recordJumpUnreadFocusFromModelIfNeeded(
        tabManager: TabManager,
        tabId: UUID,
        expectedSurfaceId: UUID?
    ) {
        let env = ProcessInfo.processInfo.environment
        guard env["CMUX_UI_TEST_JUMP_UNREAD_SETUP"] == "1" else { return }
        guard let expectedSurfaceId else { return }

        // Ensure the expectation is armed even if the view doesn't become first responder.
        armJumpUnreadFocusRecord(tabId: tabId, surfaceId: expectedSurfaceId)

        if tabManager.selectedTabId == tabId,
           tabManager.focusedSurfaceId(for: tabId) == expectedSurfaceId {
            recordJumpUnreadFocusIfExpected(tabId: tabId, surfaceId: expectedSurfaceId)
        }
    }
#endif

    func tabTitle(for tabId: UUID) -> String? {
        if let context = contextContainingTabId(tabId) {
            return context.tabManager.tabs.first(where: { $0.id == tabId })?.title
        }
        return tabManager?.tabs.first(where: { $0.id == tabId })?.title
    }

    func bringToFront(
        _ window: NSWindow,
        reason: MainWindowVisibilityController.Reason = .focusMainWindow
    ) {
        _ = mainWindowVisibilityController.focus(window, reason: reason)
    }

#if DEBUG
    func recordMultiWindowNotificationOpenFailureIfNeeded(
        tabId: UUID,
        surfaceId: UUID?,
        notificationId: UUID?,
        reason: String
    ) {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["CMUX_UI_TEST_MULTI_WINDOW_NOTIF_PATH"], !path.isEmpty else { return }

        let contextSummaries: [String] = mainWindowContexts.values.map { ctx in
            let tabIds = ctx.tabManager.tabs.map { $0.id.uuidString }.joined(separator: ",")
            let hasWindow = (ctx.window != nil) ? "1" : "0"
            return "windowId=\(ctx.windowId.uuidString) hasWindow=\(hasWindow) tabs=[\(tabIds)]"
        }

        writeMultiWindowNotificationTestData([
            "focusToken": UUID().uuidString,
            "openFailureTabId": tabId.uuidString,
            "openFailureSurfaceId": surfaceId?.uuidString ?? "",
            "openFailureNotificationId": notificationId?.uuidString ?? "",
            "openFailureReason": reason,
            "openFailureContexts": contextSummaries.joined(separator: "; "),
        ], at: path)
    }
#endif

}

#if DEBUG
private var cmuxFirstResponderGuardCurrentEventOverride: NSEvent?
private var cmuxFirstResponderGuardHitViewOverride: NSView?
#endif
private var cmuxFirstResponderGuardCurrentEventContext: NSEvent?
private var cmuxFirstResponderGuardHitViewContext: NSView?
private var cmuxFirstResponderGuardContextWindowNumber: Int?
private var cmuxFieldEditorOwningWebViewAssociationKey: UInt8 = 0

private final class CmuxFieldEditorOwningWebViewBox: NSObject {
    weak var webView: CmuxWebView?

    init(webView: CmuxWebView?) {
        self.webView = webView
    }
}

private extension NSApplication {
    @objc func cmux_accessibilityAttributeValue(_ attribute: NSAccessibility.Attribute) -> Any? {
        if Thread.isMainThread, let cache = AppDelegate.shared?.accessibilityWindowCache {
            switch cache.resolve(
                attribute: attribute,
                application: self
            ) {
            case .handled(let value):
                return value
            case .passthrough:
                break
            }
        }

        return cmux_accessibilityAttributeValue(attribute)
    }

    @objc func cmux_applicationSendEvent(_ event: NSEvent) {
        // WebKit sends a key no page handled back through here, to the key
        // window. For a key browser automation typed into a tab that is the
        // user's window: its terminal would get the text and its menus the
        // Command shortcuts. The page already received the key. Dropping it
        // also tells `cmux browser press` and the REPL that no page handled
        // it, so they run its Edit menu command on the web view.
        if event.dropResentBrowserAutomationKeyEvent() { return }
#if DEBUG
        let typingTimingStart = event.type == .keyDown ? CmuxTypingTiming.start() : nil
        let phaseTotalStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
        if event.type == .keyDown {
            CmuxTypingTiming.logEventDelay(path: "app.sendEvent", event: event)
        }
        defer {
            if event.type == .keyDown {
                let totalMs = (ProcessInfo.processInfo.systemUptime - phaseTotalStart) * 1000.0
                CmuxTypingTiming.logBreakdown(
                    path: "app.sendEvent.phase",
                    totalMs: totalMs,
                    event: event,
                    thresholdMs: 1.0,
                    parts: [("dispatchMs", totalMs)]
                )
                CmuxTypingTiming.logDuration(
                    path: "app.sendEvent",
                    startedAt: typingTimingStart,
                    event: event
                )
            }
        }
#endif
        if event.type == .leftMouseDown,
           AppDelegate.shared?.handleMinimalModeTitlebarDoubleClickMouseDown(event: event) == true {
            return
        }
        if ShortcutRecorderEventRouter.dispatchActiveRecordingEvent(
            event,
            preferredWindow: event.window ?? AppDelegate.shared?.shortcutRoutingActiveWindow ?? keyWindow ?? mainWindow
        ) || cmuxRouteApplicationUndoRedoCommandEquivalent(event) {
            return
        }
        if AppDelegate.shared?.shouldSuppressStaleCmuxMenuShortcut(event: event) == true {
            if AppDelegate.shared?.handleFocusedFileExplorerOpenSelectionShortcut(
                event,
                preferredWindow: event.window ?? keyWindow ?? mainWindow
            ) == true {
#if DEBUG
                cmuxDebugLog("app.sendEvent routed file explorer shortcut before stale cmux menu shortcut")
#endif
                return
            }
            if AppDelegate.shared?.handleConfiguredShortcutKeyEquivalent(event) == true {
#if DEBUG
                cmuxDebugLog("app.sendEvent routed configured shortcut before stale cmux menu shortcut")
#endif
                return
            }
            let responder = event.window?.firstResponder
                ?? AppDelegate.shared?.shortcutRoutingKeyWindow?.firstResponder
                ?? mainWindow?.firstResponder
            if let ghosttyView = responder.cmuxTerminalKeyEquivalentOwningGhosttyView() {
                ghosttyView.keyDown(with: event)
#if DEBUG
                cmuxDebugLog("app.sendEvent suppressed stale cmux menu shortcut and forwarded to terminal")
#endif
            } else {
#if DEBUG
                cmuxDebugLog("app.sendEvent suppressed stale cmux menu shortcut")
#endif
            }
            return
        }
        cmux_applicationSendEvent(event)
    }

    @objc func cmux_sendAction(_ action: Selector, to target: Any?, from sender: Any?) -> Bool {
        if AppDelegate.shared?.handleDetachedInspectorWindowCloseAction(
            action: action,
            target: target,
            sender: sender
        ) == true {
            return true
        }

        return cmux_sendAction(action, to: target, from: sender)
    }
}

private extension AppDelegate {
    @discardableResult
    func handleMinimalModeTitlebarDoubleClickMouseDown(event: NSEvent) -> Bool {
        windowDecorationsController.handleMinimalModeTitlebarDoubleClickMouseDown(event: event)
    }

    @discardableResult
    func handleMinimalModeSidebarChromeMouseDown(window: NSWindow, event: NSEvent) -> Bool {
        windowDecorationsController.handleMinimalModeSidebarChromeMouseDown(window: window, event: event)
    }

    @objc func handleThemesReloadNotification(_ notification: Notification) {
        let targetBundleIdentifier =
            notification.userInfo?["bundleIdentifier"] as? String
            ?? notification.object as? String
        if let targetBundleIdentifier,
           let bundleIdentifier = Bundle.main.bundleIdentifier,
           !targetBundleIdentifier.isEmpty,
           targetBundleIdentifier != bundleIdentifier {
            return
        }

        let source = GhosttySurfaceConfigurationRefresh.cmuxThemeReloadSource(
            phase: notification.userInfo?["phase"] as? String
        )
        DispatchQueue.main.async {
            self.reloadGhosttyConfigurationForCmuxThemeSource(source)
        }
    }
}

extension AppDelegate {
    func reloadGhosttyConfigurationForCmuxThemeSource(_ source: String) {
        if GhosttySurfaceConfigurationRefresh.shouldDebounceCmuxThemeReload(source: source) {
            cmuxThemePreviewReloadScheduler.schedule(
                after: .milliseconds(
                    GhosttySurfaceConfigurationRefresh.cmuxThemePreviewReloadDebounceMilliseconds
                )
            ) { [weak self] in
                self?.reloadConfiguration(source: source)
            }
            return
        }

        cmuxThemePreviewReloadScheduler.cancel()
        reloadConfiguration(source: source)
    }
}

private extension NSWindow {
    static func cmuxCommandPaletteOwnsFieldEditor(_ textView: NSTextView?, in window: NSWindow) -> Bool {
        guard let textView,
              textView.isFieldEditor,
              textView.window === window else {
            return false
        }

        if let ownerView = cmuxFieldEditorOwnerView(textView) {
            guard let container = cmuxCommandPaletteOverlayAncestor(of: ownerView) else {
                return false
            }
            return cmuxCommandPaletteOverlayIsPresented(container)
        }

        guard let container = cmuxCommandPaletteOverlayContainer(in: window) else {
            return false
        }

        return cmuxCommandPaletteOverlayIsPresented(container)
    }

    private static func cmuxCommandPaletteOverlayAncestor(of view: NSView) -> NSView? {
        var current: NSView? = view
        while let candidate = current {
            if candidate.identifier == commandPaletteOverlayContainerIdentifier {
                return candidate
            }
            current = candidate.superview
        }
        return nil
    }

    private static func cmuxCommandPaletteOverlayIsPresented(_ container: NSView) -> Bool {
        !container.isHidden && container.alphaValue > 0.001
    }

    private static func cmuxCommandPaletteOverlayContainer(in window: NSWindow) -> NSView? {
        guard let searchRoot = window.contentView?.superview ?? window.contentView else {
            return nil
        }
        var stack: [NSView] = [searchRoot]
        while let candidate = stack.popLast() {
            if candidate.identifier == commandPaletteOverlayContainerIdentifier {
                return candidate
            }
            stack.append(contentsOf: candidate.subviews)
        }
        return nil
    }

    @objc func cmux_makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if AppDelegate.shared?.browserFirstResponderBypass.isActive == true {
#if DEBUG
            cmuxDebugLog(
                "focus.guard bypassFirstResponder responder=\(String(describing: responder.map { type(of: $0) })) " +
                "window=\(ObjectIdentifier(self))"
            )
#endif
            return false
        }

        let currentEvent = Self.cmuxCurrentEvent(for: self)
        let responderWebView = responder.flatMap {
            Self.cmuxOwningWebView(for: $0, in: self, event: currentEvent)
        }
        var pointerInitiatedWebFocus = false
        var pointerInitiatedTerminalFocus = false

        if AppDelegate.shared?.shouldBlockFirstResponderChangeWhileCommandPaletteVisible(
            window: self,
            responder: responder
        ) == true {
#if DEBUG
            cmuxDebugLog(
                "focus.guard commandPaletteBlocked responder=\(String(describing: responder.map { type(of: $0) })) " +
                "window=\(ObjectIdentifier(self))"
            )
#endif
            return false
        }

        if let request = AppDelegate.shared?.terminalKeyboardFocusRequest(for: responder),
           Self.cmuxShouldAllowPointerInitiatedTerminalFocus(
               window: self,
               request: request,
               event: currentEvent
           ) {
            pointerInitiatedTerminalFocus = true
            AppDelegate.shared?.noteTerminalKeyboardFocusIntent(
                workspaceId: request.workspaceId,
                panelId: request.panelId,
                in: self
            )
#if DEBUG
            cmuxDebugLog(
                "focus.guard allowPointerTerminalFirstResponder " +
                "window=\(ObjectIdentifier(self)) " +
                "workspace=\(request.workspaceId.uuidString.prefix(5)) " +
                "panel=\(request.panelId.uuidString.prefix(5)) " +
                "eventType=\(currentEvent.map { String(describing: $0.type) } ?? "nil")"
            )
#endif
        }

        if let responder,
           AppDelegate.shared?.allowsTerminalKeyboardFocus(for: responder, in: self) == false {
#if DEBUG
            if let request = AppDelegate.shared?.terminalKeyboardFocusRequest(for: responder) {
                dlog(
                    "focus.guard blockedTerminalFirstResponder responder=\(String(describing: type(of: responder))) " +
                    "window=\(ObjectIdentifier(self)) " +
                    "workspace=\(request.workspaceId.uuidString.prefix(5)) " +
                    "panel=\(request.panelId.uuidString.prefix(5))"
                )
            } else {
                dlog(
                    "focus.guard blockedTerminalFirstResponder responder=\(String(describing: type(of: responder))) " +
                    "window=\(ObjectIdentifier(self))"
                )
            }
#endif
            return false
        }

        if let responder,
           let webView = responderWebView,
           !webView.allowsFirstResponderAcquisitionEffective {
            let pointerInitiatedFocus = Self.cmuxShouldAllowPointerInitiatedWebViewFocus(
                window: self,
                webView: webView,
                event: currentEvent
            )
            if pointerInitiatedFocus {
                pointerInitiatedWebFocus = true
#if DEBUG
                cmuxDebugLog(
                    "focus.guard allowPointerFirstResponder responder=\(String(describing: type(of: responder))) " +
                    "window=\(ObjectIdentifier(self)) " +
                    "web=\(ObjectIdentifier(webView)) " +
                    "policy=\(webView.allowsFirstResponderAcquisition ? 1 : 0) " +
                    "eventType=\(currentEvent.map { String(describing: $0.type) } ?? "nil")"
                )
#endif
            } else {
#if DEBUG
                cmuxDebugLog(
                    "focus.guard blockedFirstResponder responder=\(String(describing: type(of: responder))) " +
                    "window=\(ObjectIdentifier(self)) " +
                    "web=\(ObjectIdentifier(webView)) " +
                    "policy=\(webView.allowsFirstResponderAcquisition ? 1 : 0) " +
                    "eventType=\(currentEvent.map { String(describing: $0.type) } ?? "nil")"
                )
#endif
                return false
            }
        }
#if DEBUG
        if let responder,
           let webView = responderWebView {
            cmuxDebugLog(
                "focus.guard allowFirstResponder responder=\(String(describing: type(of: responder))) " +
                "window=\(ObjectIdentifier(self)) " +
                "web=\(ObjectIdentifier(webView)) " +
                "policy=\(webView.allowsFirstResponderAcquisition ? 1 : 0)"
            )
        }
#endif
        let result: Bool
        if pointerInitiatedWebFocus, let webView = responderWebView {
            // `NSWindow.makeFirstResponder` may run before `CmuxWebView.mouseDown(with:)`.
            // Preserve pointer intent during this synchronous responder change.
            result = webView.withPointerFocusAllowance {
                cmux_makeFirstResponder(responder)
            }
        } else {
            result = cmux_makeFirstResponder(responder)
        }
        if result {
            AppDelegate.shared?.postBrowserInspectorClickIntentIfNeeded(for: responder, in: self, event: currentEvent)
            if let fieldEditor = responder as? NSTextView, fieldEditor.isFieldEditor {
                Self.cmuxTrackFieldEditor(fieldEditor, owningWebView: responderWebView)
            } else if let fieldEditor = self.firstResponder as? NSTextView, fieldEditor.isFieldEditor {
                Self.cmuxTrackFieldEditor(fieldEditor, owningWebView: responderWebView)
            }
            AppDelegate.shared?.syncKeyboardFocusAfterFirstResponderChange(in: self)
        } else if pointerInitiatedTerminalFocus {
            AppDelegate.shared?.syncKeyboardFocusAfterFirstResponderChange(in: self)
        }
        return result
    }

    @objc func cmux_sendEvent(_ event: NSEvent) {
        let cloudMountKeyEventForwarded =
            AppDelegate.shared?.forwardCloudMountKeyEvent(window: self, event: event) == true
        if cloudMountKeyEventForwarded {
            if event.type == .keyDown {
                AppDelegate.shared?.recordTypingActivity()
            }
            return
        }
#if DEBUG
        let typingTimingStart = event.type == .keyDown ? CmuxTypingTiming.start() : nil
        let phaseTotalStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
        var contextSetupMs: Double = 0
        var focusRepairMs: Double = 0
        var folderGuardMs: Double = 0
        var originalDispatchMs: Double = 0
        let typingTimingExtra: String? = {
            guard event.type == .keyDown else { return nil }
            let responderWebView = self.firstResponder.flatMap {
                Self.cmuxOwningWebView(for: $0, in: self, event: event)
            }
            let firstResponderType = self.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
            return "browser=\(responderWebView != nil ? 1 : 0) firstResponder=\(firstResponderType)"
        }()
        if event.type == .keyDown {
            CmuxTypingTiming.logEventDelay(path: "window.sendEvent", event: event)
        }
#endif
        // recordTypingActivity runs in all builds so the autosave coordinator
        // can honor the typing quiet period in release.
        if event.type == .keyDown, let app = AppDelegate.shared, cmuxCloseFocusedTerminalFindForEscape(event: event, appDelegate: app) { return }
        let terminalInputIsRouted: Bool = {
            guard event.type == .keyDown,
                  let app = AppDelegate.shared,
                  let context = app.contextForMainWindow(self) ?? app.contextForMainTerminalWindow(self),
                  context.tabManager.selectedWorkspace?.focusedTerminalInputTarget() != nil else {
                return false
            }
            guard let firstResponder = self.firstResponder else { return true }
            return !shouldRespectForeignFirstResponder(firstResponder, in: self, isRightSidebarOwner: {
                app.isRightSidebarFocusResponder($0, in: self)
            })
        }()
        if terminalInputIsRouted { AppDelegate.shared?.recordTypingActivity() }
        if event.type == .leftMouseDown,
           AppDelegate.shared?.handleMinimalModeSidebarChromeMouseDown(window: self, event: event) == true {
            return
        }
#if DEBUG
        defer {
            if event.type == .keyDown {
                let totalMs = (ProcessInfo.processInfo.systemUptime - phaseTotalStart) * 1000.0
                CmuxTypingTiming.logBreakdown(
                    path: "window.sendEvent.phase",
                    totalMs: totalMs,
                    event: event,
                    thresholdMs: 1.0,
                    parts: [
                        ("contextSetupMs", contextSetupMs),
                        ("focusRepairMs", focusRepairMs),
                        ("folderGuardMs", folderGuardMs),
                        ("originalDispatchMs", originalDispatchMs),
                    ],
                    extra: typingTimingExtra
                )
                CmuxTypingTiming.logDuration(
                    path: "window.sendEvent",
                    startedAt: typingTimingStart,
                    event: event,
                    extra: typingTimingExtra
                )
            }
        }
        let contextSetupStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
#endif
        let previousContextEvent = cmuxFirstResponderGuardCurrentEventContext
        let previousContextHitView = cmuxFirstResponderGuardHitViewContext
        let previousContextWindowNumber = cmuxFirstResponderGuardContextWindowNumber
        cmuxFirstResponderGuardCurrentEventContext = event
        cmuxFirstResponderGuardHitViewContext = Self.cmuxHitViewForFirstResponderGuard(in: self, event: event)
        cmuxFirstResponderGuardContextWindowNumber = self.windowNumber
#if DEBUG
        if event.type == .keyDown {
            contextSetupMs = (ProcessInfo.processInfo.systemUptime - contextSetupStart) * 1000.0
        }
        let focusRepairStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
#endif
        defer {
            cmuxFirstResponderGuardCurrentEventContext = previousContextEvent
            cmuxFirstResponderGuardHitViewContext = previousContextHitView
            cmuxFirstResponderGuardContextWindowNumber = previousContextWindowNumber
        }
        if event.type == .keyDown,
           AppDelegate.shared?.repairFocusedTerminalKeyboardRoutingIfNeeded(
               window: self, event: event
           ) == true {
            return
        }
#if DEBUG
        if event.type == .keyDown {
            focusRepairMs = (ProcessInfo.processInfo.systemUptime - focusRepairStart) * 1000.0
        }
        let folderGuardStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
#endif
        let suppressionReason = beginOrContinueWindowMoveSuppressionSequenceForEvent(window: self, event: event)
        let hasActiveSuppressionSequence = activeWindowMoveSuppressionSequenceReason(window: self) != nil
        guard suppressionReason != nil || hasActiveSuppressionSequence else {
#if DEBUG
            if event.type == .keyDown {
                folderGuardMs = (ProcessInfo.processInfo.systemUptime - folderGuardStart) * 1000.0
                let originalDispatchStart = ProcessInfo.processInfo.systemUptime
                cmux_sendEvent(event)
                originalDispatchMs = (ProcessInfo.processInfo.systemUptime - originalDispatchStart) * 1000.0
                return
            }
#endif
            cmux_sendEvent(event)
            return
        }
#if DEBUG
        if event.type == .keyDown {
            folderGuardMs = (ProcessInfo.processInfo.systemUptime - folderGuardStart) * 1000.0
        }
        let originalDispatchStart = event.type == .keyDown ? ProcessInfo.processInfo.systemUptime : 0
#endif
        let shouldFinishSuppression = shouldFinishWindowMoveSuppressionSequenceAfterDispatch(window: self, event: event)

#if DEBUG
        let hitView = WindowInputRoutingContext(event: event).allowsPortalPointerHitTesting
            ? Self.cmuxHitViewForEventDispatch(in: self, event: event)
            : nil
#endif
        defer {
            let finishedReason: WindowMoveSuppressionReason?
            if shouldFinishSuppression {
                finishedReason = finishWindowMoveSuppressionSequence(window: self)
            } else {
                finishedReason = nil
            }
            #if DEBUG
            let reasonDescription = finishedReason?.rawValue ?? suppressionReason?.rawValue ?? "activeSequence"
            if shouldFinishSuppression {
                cmuxDebugLog("window.sendEvent.\(reasonDescription) finish nowMovable=\(isMovable)")
            } else {
                cmuxDebugLog("window.sendEvent.\(reasonDescription) keepSuppressed nowMovable=\(isMovable)")
            }
            #endif
        }

        #if DEBUG
        let hitDesc = hitView.map { String(describing: type(of: $0)) } ?? "nil"
        let depth = windowDragSuppressionDepth(window: self)
        let reasonDescription = suppressionReason?.rawValue ?? "activeSequence"
        cmuxDebugLog("window.sendEvent.\(reasonDescription) suppress=1 hit=\(hitDesc) movable=\(isMovable) depth=\(depth)")
        #endif

        cmux_sendEvent(event)
#if DEBUG
        if event.type == .keyDown {
            originalDispatchMs = (ProcessInfo.processInfo.systemUptime - originalDispatchStart) * 1000.0
        }
#endif
    }

    @objc func cmux_performKeyEquivalent(with event: NSEvent) -> Bool {
#if DEBUG
        let typingTimingStart = CmuxTypingTiming.start()
        defer {
            CmuxTypingTiming.logDuration(
                path: "window.performKeyEquivalent",
                startedAt: typingTimingStart,
                event: event
            )
        }
        let frType = self.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        cmuxDebugLog("performKeyEquiv: \(Self.keyDescription(event)) fr=\(frType)")
#endif

        // When a terminal owns first responder, bypass SwiftUI's hosting view:
        // after browser focus churn it can claim key equivalents without firing.
        // Non-Command keys go to Ghostty; Command keys go to the main menu.
        let firstResponderGhosttyView = self.firstResponder
            .cmuxTerminalKeyEquivalentOwningGhosttyView()
        let firstResponderWebView = self.firstResponder.flatMap {
            Self.cmuxOwningWebView(for: $0, in: self, event: event)
        }
        // Web Inspector and other web views' responders are not page content.
        let firstResponderIsPageContent = firstResponderWebView.map {
            !$0.cmuxResponderBelongsToOtherWebContent(self.firstResponder)
        } ?? false
        let firstResponderHasMarkedText = shortcutResponderHasMarkedText(self.firstResponder)
        let firstResponderIsCommandPaletteFieldEditor = Self.cmuxCommandPaletteOwnsFieldEditor(
            self.firstResponder as? NSTextView,
            in: self
        )
        let firstResponderOmnibarPanelId = browserOmnibarPanelId(for: self.firstResponder)
        let firstResponderIsTextBoxInput = self.firstResponder is TextBoxInputTextView
        // A standalone editable document text view (e.g. the file-preview
        // editor's SavingTextView) owns arrow navigation through its own
        // keyDown. Field editors (omnibar / command palette / find) are
        // excluded — they route through their dedicated paths above.
        let firstResponderIsStandaloneEditableTextView: Bool = {
            guard let textView = self.firstResponder as? NSTextView else { return false }
            return textView.isEditable && !textView.isFieldEditor
        }()
        if ShortcutRecorderEventRouter.dispatchActiveRecordingEvent(event, preferredWindow: self) {
            return true
        }
        let browserWebKitKeyDownReentry = firstResponderWebView?.browserNativeInputDeliveryOwner.isDispatchActive ?? false
        let shouldBypassPrintableOptionText = shortcutRoutingShouldBypassForPrintableOptionText(event: event)
        // AppKit can send Option-only keys through a text/terminal fast path
        // before the normal menu route. Give the shared configured-shortcut
        // dispatcher first ownership for every Option-only event; an unmatched
        // printable event still takes the text-input branch below.
        if ShortcutRoutingPolicy.isOptionOnly(event),
           !browserWebKitKeyDownReentry,
           !firstResponderHasMarkedText,
           !(firstResponderGhosttyView?.hasMarkedText() ?? false),
           AppDelegate.shared?.handleConfiguredShortcutKeyEquivalent(event) == true {
            return true
        }
        if shouldBypassPrintableOptionText {
            if browserWebKitKeyDownReentry { return false }
            let textInputTarget: NSResponder? = firstResponderGhosttyView
                ?? firstResponderWebView
                ?? self.firstResponder
            if let textInputTarget, textInputTarget !== self {
                if cmuxForceDispatchKeyDownOnce(event, to: textInputTarget, reason: "unmatched Option input") {
                    return true
                }
                // Same event already in flight on this stack (WebKit replay /
                // macOS 26 NSWindow.keyDown re-entry): decline so default
                // AppKit handling proceeds instead of looping.
                return false
            }
            return false
        }
        if cmuxRouteUndoRedoCommandEquivalentAwayFromAppKit(event, terminalView: firstResponderGhosttyView, webView: firstResponderWebView, webKitKeyDownReentry: browserWebKitKeyDownReentry) { return true }
        if let mode = AppDelegate.shared?.rightSidebarModeShortcut(for: event),
           AppDelegate.shared?.shouldRouteRightSidebarModeShortcut(in: self) == true {
            _ = AppDelegate.shared?.focusRightSidebarInActiveMainWindow(
                mode: mode,
                focusFirstItem: true,
                preferredWindow: self
            )
            return true
        }

        // A browser menu equivalent with no browser owner still belongs to the
        // focused terminal. Route this fallback before stale menu suppression,
        // whose generic terminal replay would bypass Ghostty's menu-miss path.
        if let firstResponderGhosttyView,
           AppDelegate.shared?.shortcutEventBrowserPanel(event) == nil,
           KeyboardShortcutSettings.Action.allCases.contains(where: { action in
               action.shortcutContext.forwardsMenuEquivalentToFocusedTerminal &&
                   !action.isBrowserContentShortcut &&
                   KeyboardShortcutSettings.shortcutBindings(for: action).contains {
                       $0.shortcut.matches(event: event)
                   }
           }) {
            if firstResponderGhosttyView.performKeyEquivalentAfterMenuMiss(with: event) {
                return true
            }
            if cmuxForceDispatchKeyDownOnce(
                event,
                to: firstResponderGhosttyView,
                reason: "browser surface shortcut to terminal without browser owner"
            ) {
                return true
            }
        }

        if AppDelegate.shared?.shouldSuppressStaleCmuxMenuShortcut(event: event) == true {
            if AppDelegate.shared?.handleFocusedFileExplorerOpenSelectionShortcut(event, preferredWindow: self) == true {
#if DEBUG
                cmuxDebugLog("  → consumed by file explorer shortcut before stale cmux menu shortcut")
#endif
                return true
            }
            if AppDelegate.shared?.handleConfiguredShortcutKeyEquivalent(event) == true {
#if DEBUG
                cmuxDebugLog("  → consumed by configured shortcut before stale cmux menu shortcut")
#endif
                return true
            }
            if let firstResponderGhosttyView,
               cmuxForceDispatchKeyDownOnce(
                   event,
                   to: firstResponderGhosttyView,
                   reason: "stale cmux menu shortcut terminal bypass"
               ) {
#if DEBUG
                cmuxDebugLog("  → terminal received command equivalent bypassing stale cmux menu shortcut")
#endif
                return true
            }
#if DEBUG
            cmuxDebugLog("  → suppressed stale cmux menu shortcut")
#endif
            return false
        }
        if let ghosttyView = firstResponderGhosttyView {
            // If the IME is composing and the key has no Cmd modifier, don't intercept —
            // let it flow through normal AppKit event dispatch so the input method can
            // process it. Cmd-based shortcuts should still work during composition since
            // Cmd is never part of IME input sequences.
            if ghosttyView.hasMarkedText(), !event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains(.command) {
                return false
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if !flags.contains(.command) {
                if AppDelegate.shared?.handleRoutableNumberedShortcutKeyEquivalent(event) == true {
                    return true
                }

                if shouldDispatchTerminalNavigationKeyViaFirstResponderKeyDown(
                    keyCode: event.keyCode,
                    firstResponderIsTerminal: true,
                    firstResponderHasMarkedText: ghosttyView.hasMarkedText(),
                    flags: event.modifierFlags
                ) {
                    if cmuxForceDispatchKeyDownOnce(event, to: ghosttyView, reason: "terminal arrow") {
                        return true
                    }
                    return false
                }

                let result = ghosttyView.performKeyEquivalent(with: event)
#if DEBUG
                cmuxDebugLog("  → ghostty direct: \(result)")
#endif
                return result
            }

            // Preserve Ghostty's terminal font-size shortcuts (Cmd +/−/0) when
            // the terminal is focused. Otherwise our browser menu shortcuts can
            // consume the event even when no browser panel is focused.
            if shouldRouteTerminalFontZoomShortcutToGhostty(
                firstResponderIsGhostty: true,
                flags: event.modifierFlags,
                chars: event.charactersIgnoringModifiers ?? "",
                keyCode: event.keyCode,
                literalChars: event.characters
            ) {
                if cmuxForceDispatchKeyDownOnce(event, to: ghosttyView, reason: "terminal font zoom") {
#if DEBUG
                    cmuxDebugLog("zoom.shortcut stage=window.ghosttyKeyDownDirect event=\(Self.keyDescription(event)) handled=1")
#endif
                    return true
                }
                return false
            }
        }

        if browserOmnibarShouldBypassShortcutRoutingForMarkedText(
            hasFocusedAddressBar: firstResponderOmnibarPanelId != nil,
            firstResponderHasMarkedText: firstResponderHasMarkedText,
            flags: event.modifierFlags
        ) {
            guard let target = self.firstResponder,
                  cmuxForceDispatchKeyDownOnce(
                      event,
                      to: target,
                      reason: "browser omnibar marked-text " +
                          "panel=\(firstResponderOmnibarPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil")"
                  )
            else {
                return false
            }
            return true
        }

        if shouldDispatchCommandPaletteHorizontalArrowViaFirstResponderKeyDown(
            keyCode: event.keyCode,
            firstResponderIsCommandPaletteFieldEditor: firstResponderIsCommandPaletteFieldEditor,
            firstResponderHasMarkedText: firstResponderHasMarkedText,
            flags: event.modifierFlags
        ) {
            guard let target = self.firstResponder,
                  cmuxForceDispatchKeyDownOnce(event, to: target, reason: "command palette arrow")
            else {
                return false
            }
            return true
        }

        if shouldDispatchBrowserOmnibarArrowViaFirstResponderKeyDown(
            keyCode: event.keyCode,
            firstResponderIsBrowserOmnibar: firstResponderOmnibarPanelId != nil,
            firstResponderHasMarkedText: firstResponderHasMarkedText,
            flags: event.modifierFlags
        ) {
            guard let target = self.firstResponder else { return false }
            if cmuxForceDispatchKeyDownOnce(
                event,
                to: target,
                reason: "browser omnibar arrow " +
                    "panel=\(firstResponderOmnibarPanelId.map { String($0.uuidString.prefix(5)) } ?? "nil")"
            ) {
                return true
            }
            // Reentry of the same in-flight event: use normal dispatch.
            return cmux_performKeyEquivalent(with: event)
        }

        if shouldDispatchTextBoxInputArrowViaFirstResponderKeyDown(
            keyCode: event.keyCode,
            firstResponderIsTextBoxInput: firstResponderIsTextBoxInput,
            firstResponderHasMarkedText: firstResponderHasMarkedText,
            flags: event.modifierFlags
        ) {
            guard let target = self.firstResponder,
                  cmuxForceDispatchKeyDownOnce(event, to: target, reason: "text-box input arrow")
            else {
                return false
            }
            return true
        }

        if shouldDispatchTextBoxInputControlNavViaFirstResponderKeyDown(
            charactersIgnoringModifiers: KeyboardLayout.normalizedCharacters(for: event),
            firstResponderIsTextBoxInput: firstResponderIsTextBoxInput,
            firstResponderHasMarkedText: firstResponderHasMarkedText,
            flags: event.modifierFlags
        ) {
            guard let target = self.firstResponder,
                  cmuxForceDispatchKeyDownOnce(event, to: target, reason: "text-box input control nav")
            else {
                return false
            }
            return true
        }

        // The file-preview editor and any other standalone editable NSTextView
        // would otherwise lose plain/selection/word/line arrows to the original
        // NSWindow.performKeyEquivalent. Route them to the text view's keyDown so
        // arrow navigation works as in any text editor (manaflow-ai/cmux#5227).
        if shouldDispatchEditableTextViewArrowViaFirstResponderKeyDown(
            keyCode: event.keyCode,
            firstResponderIsEditableTextView: firstResponderIsStandaloneEditableTextView,
            firstResponderHasMarkedText: firstResponderHasMarkedText,
            flags: event.modifierFlags
        ) {
            guard let target = self.firstResponder,
                  cmuxForceDispatchKeyDownOnce(event, to: target, reason: "editable text view arrow")
            else {
                return false
            }
            return true
        }

        // WebKit's focused responder can be an internal view or field editor.
        // The owning web view must receive Return so its native form handling runs.
        if shouldDispatchBrowserReturnViaFirstResponderKeyDown(
            keyCode: event.keyCode,
            firstResponderIsBrowser: firstResponderIsPageContent,
            firstResponderHasMarkedText: firstResponderHasMarkedText,
            flags: event.modifierFlags
        ) {
            // Consume only our exact synchronous replay, preventing the alert beep
            // without swallowing a different event or redispatching into WebKit.
            if cmuxIsForceDispatchingKeyDown(event) { return true }
            if browserWebKitKeyDownReentry { return false }
            guard let target = firstResponderWebView else { return false }
            if event.modifierFlags.contains(.command),
               AppDelegate.shared?.isBrowserFocusModeActive(for: target) != true,
               AppDelegate.shared?.handleBrowserSurfaceKeyEquivalent(event) == true {
                return true
            }
            if cmuxForceDispatchKeyDownOnce(event, to: target, reason: "browser Return/Enter") {
                return true
            }
            // Forwarding keyDown can re-enter performKeyEquivalent in WebKit/AppKit internals.
            // On re-entry, fall back to normal dispatch to avoid an infinite loop.
            return cmux_performKeyEquivalent(with: event)
        }

        // Browser content can lose plain arrows when performKeyEquivalent claims them before WebKit.
        if shouldDispatchBrowserArrowViaFirstResponderKeyDown(
            keyCode: event.keyCode,
            firstResponderIsBrowser: firstResponderWebView != nil,
            firstResponderHasMarkedText: firstResponderHasMarkedText,
            flags: event.modifierFlags
        ) {
            if browserWebKitKeyDownReentry { return false }
            if let focusedOmnibarField = AppDelegate.shared?.focusedBrowserOmnibarField(for: event, in: self),
               browserOmnibarPanelId(for: self.firstResponder) == nil,
               focusedOmnibarField.window === self {
                var currentEditorResponder: NSResponder? = focusedOmnibarField.currentEditor()
                if currentEditorResponder == nil || self.firstResponder !== currentEditorResponder {
                    guard self.makeFirstResponder(focusedOmnibarField) else {
#if DEBUG
                        cmuxDebugLog("  → browser arrow omnibar restore rejected")
#endif
                        return false
                    }
                    currentEditorResponder = focusedOmnibarField.currentEditor()
                }

                let omnibarResponder: NSResponder
                if let currentEditorResponder, self.firstResponder === currentEditorResponder {
                    omnibarResponder = currentEditorResponder
                } else if self.firstResponder === focusedOmnibarField {
                    omnibarResponder = focusedOmnibarField
                } else {
#if DEBUG
                    cmuxDebugLog("  → browser arrow omnibar restore did not become first responder")
#endif
                    return false
                }
                if cmuxForceDispatchKeyDownOnce(
                    event,
                    to: omnibarResponder,
                    reason: shortcutResponderHasMarkedText(omnibarResponder)
                        ? "browser arrow restored focused omnibar with marked text"
                        : "browser arrow restored focused omnibar"
                ) {
                    return true
                }
                // Reentry of the same in-flight event: use normal dispatch.
                return cmux_performKeyEquivalent(with: event)
            }

            // Match the Return/Enter forwarding guard: AppKit/WebKit can re-enter
            // performKeyEquivalent while the synthesized keyDown is in flight.
            guard let target = self.firstResponder else { return false }
            if cmuxForceDispatchKeyDownOnce(event, to: target, reason: "browser arrow") {
                return true
            }
            return cmux_performKeyEquivalent(with: event)
        }

        if let firstResponderWebView,
           firstResponderIsPageContent,
           AppDelegate.shared?.isBrowserFocusModeActive(for: firstResponderWebView) == true {
            let handled = firstResponderWebView.performKeyEquivalent(with: event)
#if DEBUG
            cmuxDebugLog("  → browser focus mode routed before cmux/menu fallback handled=\(handled ? 1 : 0)")
#endif
            return handled
        }

        if let firstResponderWebView,
           shouldRouteBrowserDocumentEditingCommandEquivalentThroughWebContentFirst(
               event,
               responder: self.firstResponder
           ) {
            let result = firstResponderWebView.performKeyEquivalent(with: event)
#if DEBUG
            cmuxDebugLog(
                "  → browser document editing command preflight " +
                (result ? "resolved before window menu path" : "left unclaimed; suppressing replay")
            )
#endif
            // The focused web view has already received this editing shortcut once.
            // `CmuxWebView.performKeyEquivalent` also runs the main-menu fallback
            // before returning, so falling through here would only replay WebKit.
            return true
        }

        if let firstResponderWebView,
           shouldRouteBrowserFindCommandEquivalentThroughWebContentFirst(
               event,
               responder: self.firstResponder,
               owningWebView: firstResponderWebView
           ) {
            let result = firstResponderWebView.performKeyEquivalent(with: event)
#if DEBUG
            if result {
                cmuxDebugLog("  → browser find command resolved before window menu path")
            } else {
                cmuxDebugLog("  → browser find command preflight left unclaimed; suppressing replay")
            }
#endif
            // The focused web view has already received this Find-family shortcut once.
            // Do not fall through into the original NSWindow.performKeyEquivalent path,
            // or WebKit can observe the same key equivalent a second time before AppKit
            // reaches keyDown/menu fallback.
            return true
        }

        if AppDelegate.shared?.handleBrowserSurfaceKeyEquivalent(event) == true {
#if DEBUG
            cmuxDebugLog("  → consumed by handleBrowserSurfaceKeyEquivalent")
#endif
            return true
        }

        if let firstResponderGhosttyView, shouldRouteCommandEquivalentDirectlyToMainMenu(event) {
            if AppDelegate.shared?.shouldForwardBrowserSurfaceShortcutToTerminal(event) == true {
                if firstResponderGhosttyView.performKeyEquivalentAfterMenuMiss(with: event) { return true }
                if cmuxForceDispatchKeyDownOnce(
                    event,
                    to: firstResponderGhosttyView,
                    reason: "browser surface shortcut to terminal"
                ) {
                    return true
                }
                return false
            }
            if AppDelegate.shared?.shouldRouteGhosttyGotoSplitCycleShortcutToTerminal(event) == true,
               firstResponderGhosttyView.performKeyEquivalentAfterMenuMiss(with: event) {
#if DEBUG
                cmuxDebugLog("  → terminal goto_split cycle handled before mainMenu")
#endif
                return true
            }
            guard let mainMenu = NSApp.mainMenu else { return false }
            let consumedByMenu = mainMenu.performKeyEquivalent(with: event)
#if DEBUG
            if browserZoomShortcutTraceCandidate(
                flags: event.modifierFlags,
                chars: event.charactersIgnoringModifiers ?? "",
                keyCode: event.keyCode,
                literalChars: event.characters
            ) {
                cmuxDebugLog(
                    "zoom.shortcut stage=window.mainMenuBypass event=\(Self.keyDescription(event)) " +
                    "consumed=\(consumedByMenu ? 1 : 0) fr=GhosttyNSView"
                )
            }
#endif
            if !consumedByMenu {
                if firstResponderGhosttyView.consumeUnavailableCopyMenuAction(event) {
#if DEBUG
                    cmuxDebugLog("  → mainMenu miss; consumed unavailable terminal Copy")
#endif
                    return true
                }
                // After a direct-to-menu miss, let Ghostty resolve the command key
                // through its normal binding path so user key overrides still win.
                let consumedByGhostty = firstResponderGhosttyView.performKeyEquivalentAfterMenuMiss(with: event)
#if DEBUG
                cmuxDebugLog("  → mainMenu miss; ghostty command path: \(consumedByGhostty)")
#endif
                if consumedByGhostty {
                    return true
                }
            } else {
#if DEBUG
                cmuxDebugLog("  → consumed by mainMenu (bypassed SwiftUI)")
#endif
                return true
            }
        }

        let result = cmux_performKeyEquivalent(with: event)
#if DEBUG
        if result { cmuxDebugLog("  → consumed by original performKeyEquivalent") }
#endif
        return result
    }

    private static func cmuxOwningWebView(for responder: NSResponder) -> CmuxWebView? {
        if let webView = responder as? CmuxWebView {
            return webView
        }

        if let view = responder as? NSView,
           let webView = cmuxOwningWebView(for: view) {
            return webView
        }

        // NSTextView.delegate is unsafe-unretained in AppKit. Reading it here while
        // a responder chain is tearing down can trap with "unowned reference".
        var current = responder.nextResponder
        while let next = current {
            if let webView = next as? CmuxWebView {
                return webView
            }
            if let view = next as? NSView,
               let webView = cmuxOwningWebView(for: view) {
                return webView
            }
            current = next.nextResponder
        }

        return nil
    }

    static func cmuxOwningWebView(
        for responder: NSResponder,
        in window: NSWindow,
        event: NSEvent?
    ) -> CmuxWebView? {
        if browserOmnibarPanelId(for: responder) != nil {
            return nil
        }

        // Browser find runs in the portal slot alongside the hosted WKWebView.
        // Treat its native field editor chain as browser chrome, not as web content,
        // so Cmd+F can move first responder into the find field while web focus is suppressed.
        if BrowserWindowPortalRegistry.searchOverlayPanelId(for: responder, in: window) != nil {
            return nil
        }

        if let webView = cmuxOwningWebView(for: responder) {
            return webView
        }

        guard let textView = responder as? NSTextView, textView.isFieldEditor else {
            return nil
        }

        if let event,
           let hitWebView = cmuxPointerHitWebView(in: window, event: event) {
            cmuxTrackFieldEditor(textView, owningWebView: hitWebView)
            return hitWebView
        }

        return cmuxTrackedOwningWebView(for: textView)
    }

    private static func cmuxOwningWebView(for view: NSView) -> CmuxWebView? {
        if let webView = view as? CmuxWebView {
            return webView
        }

        var current: NSView? = view.superview
        while let candidate = current {
            if let webView = candidate as? CmuxWebView {
                return webView
            }
            if String(describing: type(of: candidate)).contains("WindowBrowserSlotView"),
               let portalWebView = cmuxUniqueBrowserWebView(in: candidate) {
                // Portal-hosted browser chrome (for example the Cmd+F overlay) is a
                // sibling of the hosted WKWebView inside WindowBrowserSlotView, not a
                // descendant of it. Allow native text-entry controls in that slot to
                // acquire first responder directly, but keep generic sibling views
                // associated with the hosted web view so blocked browser focus policy
                // still protects inspector/overlay chrome from stray focus changes.
                if view === portalWebView || view.isDescendant(of: portalWebView) {
                    return portalWebView
                }
                if cmuxAllowsPortalSlotTextEntryFocus(view) {
                    return nil
                }
                return portalWebView
            }
            current = candidate.superview
        }

        return nil
    }

    private static func cmuxAllowsPortalSlotTextEntryFocus(_ view: NSView) -> Bool {
        var current: NSView? = view
        while let candidate = current {
            if let textField = candidate as? NSTextField {
                return textField.isEditable || textField.acceptsFirstResponder
            }
            if let textView = candidate as? NSTextView {
                return textView.isEditable || textView.isSelectable || textView.isFieldEditor
            }
            current = candidate.superview
        }
        return false
    }

    private static func cmuxUniqueBrowserWebView(in root: NSView) -> CmuxWebView? {
        var stack: [NSView] = [root]
        var found: CmuxWebView?
        while let current = stack.popLast() {
            if let webView = current as? CmuxWebView {
                if found == nil {
                    found = webView
                } else if found !== webView {
                    return nil
                }
            }
            stack.append(contentsOf: current.subviews)
        }
        return found
    }

    private static func cmuxCurrentEvent(for window: NSWindow) -> NSEvent? {
#if DEBUG
        if let override = cmuxFirstResponderGuardCurrentEventOverride {
            return override
        }
#endif
        if cmuxFirstResponderGuardContextWindowNumber == window.windowNumber {
            return cmuxFirstResponderGuardCurrentEventContext
        }
        return NSApp.currentEvent
    }

    private static func cmuxHitViewInThemeFrame(in window: NSWindow, event: NSEvent) -> NSView? {
        guard let contentView = window.contentView,
              let themeFrame = contentView.superview else {
            return nil
        }
        let pointInTheme = themeFrame.convert(event.locationInWindow, from: nil)
        return themeFrame.hitTest(pointInTheme)
    }

    private static func cmuxHitViewInContentView(in window: NSWindow, event: NSEvent) -> NSView? {
        guard let contentView = window.contentView else {
            return nil
        }
        return contentView.cmuxHitTest(windowPoint: event.locationInWindow)
    }

    private static func cmuxTopHitViewForEvent(in window: NSWindow, event: NSEvent) -> NSView? {
        if let hitInThemeFrame = cmuxHitViewInThemeFrame(in: window, event: event) {
            return hitInThemeFrame
        }
        return cmuxHitViewInContentView(in: window, event: event)
    }

    private static func cmuxHitViewForEventDispatch(in window: NSWindow, event: NSEvent) -> NSView? {
        if event.windowNumber != 0, event.windowNumber != window.windowNumber {
            return nil
        }
        if let eventWindow = event.window, eventWindow !== window {
            return nil
        }
        return cmuxTopHitViewForEvent(in: window, event: event)
    }

    private static func cmuxHitViewForFirstResponderGuard(in window: NSWindow, event: NSEvent) -> NSView? {
        guard WindowInputRoutingContext(event: event).allowsFirstResponderHitTesting else { return nil }
        return cmuxHitViewForEventDispatch(in: window, event: event)
    }

    private static func cmuxHitViewForCurrentEvent(in window: NSWindow, event: NSEvent) -> NSView? {
#if DEBUG
        if let override = cmuxFirstResponderGuardHitViewOverride {
            return override
        }
#endif
        if cmuxFirstResponderGuardContextWindowNumber == window.windowNumber,
           let contextHitView = cmuxFirstResponderGuardHitViewContext {
            return contextHitView
        }
        return cmuxTopHitViewForEvent(in: window, event: event)
    }

    private static func cmuxTrackFieldEditor(_ fieldEditor: NSTextView, owningWebView webView: CmuxWebView?) {
        if let webView {
            objc_setAssociatedObject(
                fieldEditor,
                &cmuxFieldEditorOwningWebViewAssociationKey,
                CmuxFieldEditorOwningWebViewBox(webView: webView),
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        } else {
            objc_setAssociatedObject(
                fieldEditor,
                &cmuxFieldEditorOwningWebViewAssociationKey,
                nil,
                .OBJC_ASSOCIATION_RETAIN_NONATOMIC
            )
        }
    }

    private static func cmuxTrackedOwningWebView(for fieldEditor: NSTextView) -> CmuxWebView? {
        guard let box = objc_getAssociatedObject(
            fieldEditor,
            &cmuxFieldEditorOwningWebViewAssociationKey
        ) as? CmuxFieldEditorOwningWebViewBox else {
            return nil
        }
        guard let webView = box.webView else {
            cmuxTrackFieldEditor(fieldEditor, owningWebView: nil)
            return nil
        }
        return webView
    }

    private static func cmuxEventAllowsFirstResponderHitTesting(_ event: NSEvent) -> Bool {
        WindowInputRoutingContext(event: event).allowsFirstResponderHitTesting
    }

    private static func cmuxPointerEventTargetsWindow(_ event: NSEvent, _ window: NSWindow) -> Bool {
        if event.windowNumber != 0, event.windowNumber != window.windowNumber {
            return false
        }
        if let eventWindow = event.window, eventWindow !== window {
            return false
        }
        return true
    }

    private static func cmuxPointerHitWebView(in window: NSWindow, event: NSEvent) -> CmuxWebView? {
        guard cmuxEventAllowsFirstResponderHitTesting(event) else { return nil }
        guard cmuxPointerEventTargetsWindow(event, window) else { return nil }
        if let portalWebView = BrowserWindowPortalRegistry.webViewAtWindowPoint(
            event.locationInWindow,
            in: window
        ) as? CmuxWebView {
            return portalWebView
        }
        guard let hitView = cmuxHitViewForCurrentEvent(in: window, event: event) else {
            return nil
        }
        return cmuxOwningWebView(for: hitView)
    }

    private static func cmuxPointerHitGhosttyView(in window: NSWindow, event: NSEvent) -> GhosttyNSView? {
        guard cmuxEventAllowsFirstResponderHitTesting(event) else { return nil }
        guard cmuxPointerEventTargetsWindow(event, window) else { return nil }
        guard let hitView = cmuxHitViewForCurrentEvent(in: window, event: event) else {
            return nil
        }
        return hitView.cmuxTerminalFocusOwningGhosttyView()
    }

    private static func cmuxShouldAllowPointerInitiatedTerminalFocus(
        window: NSWindow,
        request: AppDelegate.TerminalKeyboardFocusRequest,
        event: NSEvent?
    ) -> Bool {
        guard let event,
              let hitGhosttyView = cmuxPointerHitGhosttyView(in: window, event: event) else {
            return false
        }
        return hitGhosttyView === request.ghosttyView
    }

    private static func cmuxShouldAllowPointerInitiatedWebViewFocus(
        window: NSWindow,
        webView: CmuxWebView,
        event: NSEvent?
    ) -> Bool {
        guard let event,
              let hitWebView = cmuxPointerHitWebView(in: window, event: event) else {
            return false
        }
        return hitWebView === webView
    }

}

// MARK: - CmuxUpdater seams

/// Conforms the composition root to updater host actions, retry, and relaunch seams.
/// `checkForUpdatesInCustomUI()` is satisfied by the main `AppDelegate` declaration.
extension AppDelegate: UpdateActionDelegate, UpdateActionsHost {
    func updaterRequestsRetryCheckForUpdates() {
        checkForUpdates(nil)
    }

    func updaterWillRelaunchApplication() {
        isRelaunchingForUpdate = true
        persistSessionForUpdateRelaunch()
        NSApp.invalidateRestorableState()
        for window in NSApp.windows {
            window.invalidateRestorableState()
        }
    }

    func attemptUpdate() {
        attemptUpdate(nil)
    }

    func copyUpdateDetails(_ text: String) -> Bool {
        GhosttyApp.terminalPasteboard.writeString(
            text,
            to: .general
        )
    }

    var updateLogPath: String {
        updateLog.logPath()
    }
}

// MARK: - CmuxAppKitSupportUI seam conformance

extension AppDelegate: WindowDecorating {}

/// Internal bridge for key-event routing. The browser ownership implementation
/// stays private to AppDelegate.swift while the replay guard remains in its
/// focused source file.
extension NSWindow {
    static func cmuxOwningWebViewForKeyRouting(
        for responder: NSResponder,
        in window: NSWindow,
        event: NSEvent?
    ) -> CmuxWebView? {
        cmuxOwningWebView(for: responder, in: window, event: event)
    }
}
