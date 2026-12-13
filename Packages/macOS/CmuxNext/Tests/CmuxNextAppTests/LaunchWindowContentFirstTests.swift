import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextLayout
import CmuxNextTestSupport
import Testing

/// Leo's never-blank first launch frame: a window is ordered in with its content
/// already installed. A restore launch's window drew one solid white frame at
/// 1830 ms (the backdrop alone) because `makeController` presented it in the
/// turn it was made, and its workspace (the launch snapshot's, else the
/// connecting state) went in a main-actor hop later.
@MainActor @Suite(.serialized, .closesItsWindows)
struct LaunchWindowContentFirstTests {
    @MainActor private final class Presented {
        var installed: [Bool] = []
    }

    @Test func theLaunchWindowIsOrderedInWithItsContentInstalled() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        let presented = Presented()
        // The hook runs as each window is ordered in, before AppKit draws it.
        services.windows.onPresent = { controller in
            presented.installed.append(controller.content != nil || controller.connectingView != nil)
        }
        services.windows.restoreWhenLoaded()
        defer { for controller in services.windows.controllers { controller.window?.close() } }

        #expect(presented.installed == [true], "the launch window was ordered in before its content: a frame of backdrop alone")
    }

    @Test func aLaunchWithoutStageZeroWaitsForAuthoritativeRestore() {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        services.windows.deferLaunchPresentation = true
        services.windows.launchWindowID = "deferred-launch"
        let presented = Presented()
        var firstWindowCalls = 0
        services.windows.onPresent = { controller in
            presented.installed.append(controller.content != nil || controller.connectingView != nil)
        }
        services.windows.onFirstWindow = { _ in firstWindowCalls += 1 }

        let launch = services.windows.makeController(for: WindowRegistry.Window(id: "deferred-launch"))
        defer { launch.window?.close() }
        #expect(presented.installed.isEmpty, "the provisional launch controller was presented before restore applied the saved registry")
        #expect(firstWindowCalls == 0, "the first-window hook ran for a controller that was still hidden")

        services.windows.presentDeferredLaunchWindowIfNeeded()
        #expect(presented.installed == [true], "the deferred launch window was not presented with its content installed")
        #expect(firstWindowCalls == 1, "the first-window hook did not run when the deferred window became visible")
    }

    @Test func aLaunchWithoutDaemonSnapshotFallsBackToConnectingState() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        services.windows.ordersWindowsIn = false
        services.windows.deferLaunchPresentation = true
        services.windows.deferredLaunchPresentationFallbackDelay = .zero
        services.windows.launchWindowID = "deferred-launch-fallback"
        let presented = Presented()
        services.windows.onPresent = { controller in
            presented.installed.append(controller.content != nil || controller.connectingView != nil)
        }

        let launch = services.windows.makeController(for: WindowRegistry.Window(id: "deferred-launch-fallback"))
        defer { launch.window?.close() }
        #expect(presented.installed.isEmpty, "the provisional launch controller was presented before the fallback deadline")

        for _ in 0..<20 where presented.installed.isEmpty { await Task.yield() }
        #expect(presented.installed == [true], "a missing daemon snapshot left the launch window hidden")
    }
}
