import CmuxNextCompat
public import CmuxNextDesign
public import CmuxNextWakeups
import Foundation

/// Chromium's framework for a relaunch whose last quit left a Chromium page on screen (a restored agent chat): read
/// into the file cache from the app's `main`, before any window or engine exists, and `CefInitialize` let through
/// before the first frame instead of after it. The restored page asks for its Chromium tab as the launch window builds
/// and waits on both before `agent_pane.painted`: on a cold file cache (every update relaunch) the framework read alone
/// took about 2 s (``CEFFrameworkPrefetch``), and the first-frame gate (CMUX-571) held `CefInitialize` behind the frame
/// that page is part of.
///
/// A saved chat also starts the keychain preparation before its live page asks. `CefInitialize` still runs on the
/// main thread when the page (or the warm start) asks. A launch with no saved chat keeps the first-frame gate.
///
/// ```swift
/// let chromium = CEFLaunchPrefetch()
/// chromium.start(on: work) { savedPagesExist() }                       // in main
/// chromium.preload(cef, firstFrame: firstFrame)                       // once the engine exists
/// ```
public nonisolated final class CEFLaunchPrefetch: Sendable {
    // concurrency-allow: a short critical section over one optional flag, written once by the lane thread and read
    // once by the main thread, with no I/O under it.
    private let restoresPage = Mutex<Bool?>(nil)
    /// When the engine asks before the lane answers, a saved page triggers preparation and opens its gate.
    @MainActor private var pendingRestore: (@MainActor () -> Void)?
    private let locate: @Sendable () -> CEFRuntimeLayout?
    private let read: @Sendable (CEFRuntimeLayout) -> Void

    /// The app's embedded runtime (``CEFRuntimeLayout/locate(bundle:environment:fileManager:)``), read with
    /// ``CEFFrameworkPrefetch/readBinary(_:)``.
    public convenience init() {
        self.init(locate: { CEFRuntimeLayout.locate() }, read: { CEFFrameworkPrefetch.readBinary($0) })
    }

    /// - Parameters:
    ///   - locate: Finds the runtime. Tests pass spies.
    ///   - read: Reads its binary into the file cache. Tests pass spies.
    init(locate: @escaping @Sendable () -> CEFRuntimeLayout?, read: @escaping @Sendable (CEFRuntimeLayout) -> Void) {
        self.locate = locate
        self.read = read
    }

    /// On `work`'s files lane at ``WorkPriority/userVisible`` (its own serial slot, beside the launch snapshot and the
    /// saved pages' reads at user-blocking): asks `likely` whether the last quit left a page on screen, records the
    /// answer for ``initializeGate(_:onRestore:)``, and when it did, finds the runtime and reads its framework binary into the
    /// file cache.
    public func start(on work: BackgroundWork, when likely: @escaping @Sendable () -> Bool) {
        work.post(.userVisible, mayBlock: .files) { [self] in
            let likely = likely()
            restoresPage.withLock { $0 = likely }
            // The engine may already have asked (a loaded Mac's lane ran behind `finishLaunching`): its gate opens now.
            if likely {
                MainDelivery().run { [self] in
                    let restore = pendingRestore
                    pendingRestore = nil
                    restore?()
                }
            }
            guard likely, let layout = locate() else { return }
            read(layout)
        }
    }

    /// Map the framework at once when a saved Chromium page is restoring (or still checking),
    /// overlapping keychain preparation with the native launch frame. When no saved page exists,
    /// keep `firstFrame` as the initialize gate and defer `engine.preload()` until after the first
    /// frame commits so empty launches avoid starting Chromium tasks before first paint.
    @MainActor
    public func preload(_ engine: CEFEngine, firstFrame: FirstFrameGate,
                        isLiveWebActive: @escaping @MainActor () -> Bool = { false }) {
        let gate = initializeGate(firstFrame) { [weak engine] in
            guard let engine, !isLiveWebActive(),
                  engine.unavailableReason == nil else { return }
            engine.adoptStores()
            _ = CEFRuntime.shared.prepareKeychain(environment: ProcessInfo.processInfo.environment)
        }
        engine.initializeAfter(gate)
        if gate === firstFrame {
            firstFrame.afterOpen([{ [weak engine] in engine?.preload() }])
        } else {
            engine.preload()
        }
    }

    /// What `CEFEngine.initializeAfter` gets: nil (`CefInitialize` at once) when the last quit left a page on screen,
    /// since that page is part of the first frame; `firstFrame` when it did not. When the lane has not answered yet, a
    /// gate that opens with `firstFrame` or as soon as the lane finds a saved page, whichever is first: before, an
    /// unanswered lane kept the first-frame gate, so on a loaded launch a restored chat's `CefInitialize` and framework
    /// map waited behind the frame that chat is part of (a NIGHTLY cold chat open painted at 5,087 ms).
    @MainActor
    func initializeGate(_ firstFrame: FirstFrameGate, onRestore: @escaping @MainActor () -> Void) -> FirstFrameGate? {
        switch restoresPage.withLock({ $0 }) {
        case true?:
            onRestore()
            return nil
        case false?: return firstFrame
        case nil:
            let either = FirstFrameGate()
            firstFrame.whenOpen { [weak either] in either?.open() }
            pendingRestore = {
                onRestore()
                either.open()
            }
            return either
        }
    }
}
