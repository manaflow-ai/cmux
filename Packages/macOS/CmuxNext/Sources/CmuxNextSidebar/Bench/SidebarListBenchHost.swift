#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
public import CmuxNextControl
import CmuxNextDesign
public import CmuxNextSettings
import Foundation

/// The sidebar list bench's own window (reports/metal-sidebar/PLAN.md): today's sidebar (`SidebarContainerView`, as
/// a window mounts it) over a `SidebarModel` of its own, at the left of a 1280×800 pt window whose rest is empty. The
/// app's windows, their rows and their feeds are left alone, and none of their model work runs in the bench's model.
/// Nothing exists until the first `debug.list_bench` call, or a launch with `CMUX_LIST_BENCH`.
@MainActor
public final class SidebarListBenchHost {
    /// The bench window's size, points: runs and stills, the old list and the Metal list alike.
    public static let windowSize = NSSize(width: 1280, height: 800)
    private var session: SidebarListBenchSession?
    private var window: NSWindow?
    private var scope: ThemeScope?

    public init() {}

    /// A host that starts the environment's run when `CMUX_LIST_BENCH` asks for one (``SidebarListBenchSession``).
    public static func startingFromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> SidebarListBenchHost {
        let host = SidebarListBenchHost()
        guard ListBenchDriver.Options.fromEnvironment(environment) != nil else { return host }
        // task-owner: one run per launch, ended by its own phases; bench builds only. main-hop-allow: made on the main
        // actor (the app's control registration); the run waits on its own window's frames.
        Task { await host.current().runFromEnvironment(environment) }
        return host
    }

    /// `debug.list_bench` (``SidebarListBenchSession/handle(_:)``) on a host that starts the launch run
    /// (``startingFromEnvironment(_:)``). Answers when a run ends: an hour at most.
    public static func controlMethod() -> ControlMethod {
        let host: SidebarListBenchHost = startingFromEnvironment()
        let method: ControlMethod = ControlMethod.async("debug.list_bench") { (call: ControlCall) async -> CmuxNextSettings.JSONValue in
            await host.handle(call.params)
        }
        return method.withDeadline(ControlMethod.Deadline.fixed(Duration.seconds(3_600)))
    }

    /// `debug.list_bench` (``SidebarListBenchSession/handle(_:)``).
    public func handle(_ params: [String: JSONValue]) async -> JSONValue {
        await current().handle(params)
    }

    /// The session, its window made and shown on first use.
    func current() -> SidebarListBenchSession {
        if let session { return session }
        let model: SidebarModel = SidebarModel()
        let container: SidebarContainerView = SidebarContainerView(model: model)
        // The bench window's theme scope: the registries hold scopes weakly, so the host keeps it.
        let scope: ThemeScope = ThemeScope(level: .room)
        let window: NSWindow = Self.window(holding: container, scope: scope)
        container.restore(width: nil, presentation: SidebarPresentation.shown)
        // The bench's own window takes key, as the window of a sidebar a person uses has it (bench builds, a fleet Mac).
        window.makeKeyAndOrderFront(nil) // focus-route: the bench window's own key, debug.list_bench on a fleet Mac only
        window.contentView?.layoutSubtreeIfNeeded()
        let session: SidebarListBenchSession = SidebarListBenchSession(sidebar: container.sidebarView)
        self.window = window
        self.scope = scope
        self.session = session
        return session
    }

    /// A 1280x800 pt window, the sidebar at its left edge as a window mounts it, 80 pt in and 40 pt down from the main
    /// screen's top left, above the app's own windows (a window out of sight drops its display link).
    private static func window(holding container: SidebarContainerView, scope: ThemeScope) -> NSWindow {
        let root: NSView = NSView()
        root.wantsLayer = true
        root.addSubview(container)
        let pins: [NSLayoutConstraint] = [
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.topAnchor.constraint(equalTo: root.topAnchor),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ]
        NSLayoutConstraint.activate(pins)
        let style: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        let window: NSWindow = NSWindow(contentRect: NSRect(origin: .zero, size: windowSize), styleMask: style,
                                        backing: .buffered, defer: false)
        window.title = "Sidebar list bench"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.level = .floating
        // The window kit's install, as every app window gets it: the main window's backdrop (material and tint) under
        // the sidebar, whose glass and label colors are made for it. Its own active-look scope keeps the key look; its
        // own room scope inherits the app's theme and is the one a look fallback colors (ListBenchAppearance).
        window.install(kind: .debugSettings, content: root, scope: scope, activeLook: ActiveLookScope())
        if let visible: NSRect = NSScreen.main?.visibleFrame {
            window.setFrameTopLeftPoint(NSPoint(x: visible.minX + 80, y: visible.maxY - 40))
        }
        return window
    }
}
#endif
