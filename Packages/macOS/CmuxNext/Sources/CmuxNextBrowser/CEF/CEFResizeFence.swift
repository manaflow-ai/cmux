import AppKit
import CmuxNextCompat
import CmuxNextDesign
import QuartzCore

/// Window frame sync (fork API 32, `cmux_browser_resize_fence`; plans/cmux-next/cef-layer-hosting-DESIGN.md, FRAME OWNER
/// S5), off unless `CMUX_CEF_RESIZE_FENCE=1` (a measured arm): in the turn that resizes hosted pages, the window's
/// Core Animation commit is fenced (`-[CAContext createFencePort]`) and each resized page's GPU process sets that fence
/// on its first frame at the new size. The render server holds the pane's commit for the page's frame, and the next
/// step's drawing waits for it on main (`CABackingStoreSynchronize`): why it is off (the user's rule, 2026-11-28).
///
/// One fence per window per run-loop turn; every hosted page resized in that turn joins it. The process's one set of
/// open fences is ``CEFRuntime/resizeFences``; each ``CEFLayerHosting`` is handed it.
@MainActor
final class CEFResizeFences {
    /// Asks the fork to take `port` for one page; true when it did (its `done` then comes once, on the main thread).
    typealias Join = (_ port: mach_port_t, _ done: @escaping @MainActor (_ presented: Bool) -> Void) -> Bool

    /// This turn's fence of each window.
    private var current: [ObjectIdentifier: CEFResizeFence] = [:]
    private let clock: any Clock<Duration>
    private let makePort: @MainActor (CALayer) -> mach_port_t?

    /// - Parameters:
    ///   - clock: runs this app's deadline of each fence.
    ///   - makePort: the fence of the window of a layer (`-[CAContext createFencePort]` by default; tests pass a port
    ///     of their own).
    init(clock: any Clock<Duration> = ContinuousClock(),
         makePort: @escaping @MainActor (CALayer) -> mach_port_t? = { CEFResizeFence.createFencePort(layer: $0) }) {
        self.clock = clock
        self.makePort = makePort
    }

    /// Joins one page resized in this turn to `window`'s fence for this turn (made on first use).
    /// - Parameters:
    ///   - layer: any layer of the window's tree (its context is the window's).
    ///   - timeoutMs: the GPU's deadline for the page's frame; this app's own comes one refresh later.
    /// - Returns: Whether the page joined.
    @discardableResult
    func join(window: NSWindow, layer: CALayer, timeoutMs: Int32, refreshMs: Double, ask: Join) -> Bool {
        let key = ObjectIdentifier(window)
        let asked = CEFTrackerStats.now()
        let fence: CEFResizeFence
        if let open = current[key] {
            fence = open
        } else {
            guard let port = makePort(layer) else { return false }
            fence = CEFResizeFence(port: port)
            current[key] = fence
            CEFHostView.trackerStats.resizeFences += 1
            // The resize step this fence holds the commit of (`ResizeStepTimes`, while its log streams).
            fence.step = ResizeStepTimes.openStep
            if fence.step != nil {
                fence.opened = DispatchTime.now().uptimeNanoseconds
                ResizeStepTimes.note("fence_open", ms: Double(timeoutMs), step: fence.step)
            }
            // After this turn no page joins; a fence nobody joined goes at once.
            CEFLayerHosting.atEndOfTurn { [weak self] in
                if self?.current[key] === fence { self?.current[key] = nil }
                fence.seal()
            }
            // This app's own deadline: the commit never waits longer than the GPU's deadline and one refresh.
            let clock = clock
            let after = Duration.milliseconds(Int64(timeoutMs)) + .microseconds(Int64(max(refreshMs, 1) * 1_000))
            // The deadline runs off the main actor and holds the fence's send right (``CEFFenceRight``) until it or
            // `drop()` frees it: once the turn ended nothing else does, and a right freed with nobody dropping it would hold
            // the window's commits for good. Off the main actor, because the render server holds every later commit of
            // the window while the fence is open: a main thread busy in one of those commits (or anything else) cannot
            // run a main-actor deadline, so the fence stayed open past its deadline for as long as the main thread was
            // busy. Nightly c6ff12463, s9-browser-w30 divider drag: both fences of each round expired, and those rounds
            // showed 3 or 4 frames in about 900 ms (frame p50 242 ms, max 928 ms).
            let right = fence.right
            fence.deadline = Task.detached { [weak fence] in
                // wakeup-allow: one-shot deadline of one resize turn (a frame or two), cancelled when every page reported
                do { try await clock.sleep(for: after) } catch { return }
                guard right.drop() else { return }
                Task { @MainActor [fence] in
                    CEFHostView.trackerStats.resizeFencesExpired += 1
                    fence?.expired()
                }
            }
        }
        // The page's `done` keeps its fence: after the turn nothing else does (the turn's table lets it go, the deadline
        // holds only the right), and a fence gone before its pages report never drops its right, which then held the
        // window's commits until the deadline (base red: CEFLayerHostingTests.aFenceOutlivesItsTurnUntilItsPagesReport).
        // The fork calls `done` once and then lets it go, so the fence goes with the last of them.
        let joined = ask(fence.right.port) { [fence] presented in
            if presented { CEFHostView.trackerStats.resizeFencePresented += 1 } else { CEFHostView.trackerStats.resizeFenceMissed += 1 }
            CEFHostView.trackerStats.resizeFenceReplied(after: CEFTrackerStats.now() - asked)
            fence.note("fence_page", presented ? 1 : 0, presented ? " presented=1" : " presented=0")
            fence.outstanding -= 1
            if fence.outstanding <= 0, fence.sealed { fence.drop() }
        }
        if joined {
            fence.outstanding += 1
            CEFHostView.trackerStats.resizeFenceJoined += 1
        }
        return joined
    }
}

/// One window's fence of one turn (``CEFResizeFences``).
@MainActor
final class CEFResizeFence {
    fileprivate let right: CEFFenceRight
    fileprivate var outstanding = 0
    fileprivate var sealed = false
    fileprivate var deadline: Task<Void, Never>?
    /// The resize step whose commit this fence holds, and when it opened (uptime ns), while the step log streams.
    fileprivate var step: UInt64?
    fileprivate var opened: UInt64 = 0

    fileprivate init(port: mach_port_t) {
        right = CEFFenceRight(port: port)
    }

    fileprivate func seal() {
        sealed = true
        if outstanding <= 0 { drop() }
    }

    /// A fact of this fence for its step's log and the flight recorder (`fence_page`, `fence_released`): the time since
    /// it opened, and its outcome as `value` (a page: 1 presented; a release: 1 expired).
    fileprivate func note(_ phase: String, _ value: Double, _ detail: @autoclosure () -> String) {
        guard let step else { return }
        ResizeStepTimes.note(phase, ms: Double(DispatchTime.now().uptimeNanoseconds &- opened) / 1_000_000, step: step, value: value,
                             detail: detail())
    }

    /// The deadline freed the right before every page reported (``CEFFenceRight``, off the main actor).
    fileprivate func expired() {
        note("fence_released", 1, " expired=1 outstanding=\(outstanding)")
        outstanding = 0
        deadline = nil
    }

    fileprivate func drop() {
        guard right.drop() else { return }
        note("fence_released", 0, " expired=0")
        outstanding = 0
        deadline?.cancel()
        deadline = nil
    }

    /// `-[CAContext createFencePort]` on the context of `layer`'s tree (QuartzCore SPI, as Chromium's
    /// `CALayerTreeCoordinator` and WebKit use it): the render server holds this transaction's commit of that context,
    /// and the ones after it, until every send right of the port is gone.
    static func createFencePort(layer: CALayer) -> mach_port_t? {
        let contextGetter = #selector(CEFFenceSPI.cmuxContext)
        let create = #selector(CEFFenceSPI.cmuxCreateFencePort)
        guard layer.responds(to: contextGetter),
              let context = layer.perform(contextGetter)?.takeUnretainedValue() as? NSObject,
              context.responds(to: create) else { return nil }
        typealias CreateFencePort = @convention(c) (NSObject, Selector) -> mach_port_t
        let call = unsafeBitCast(context.method(for: create), to: CreateFencePort.self)
        let port = call(context, create)
        return port == mach_port_t(MACH_PORT_NULL) ? nil : port
    }
}

/// The app's send right on one fence, freed once by whichever comes first: every page reported (main actor) or the
/// fence's deadline (off the main actor, ``CEFResizeFences/join(window:layer:timeoutMs:refreshMs:ask:)``).
nonisolated final class CEFFenceRight: Sendable {
    private let name: Mutex<mach_port_t>

    init(port: mach_port_t) { name = Mutex(port) }

    /// The port while the right is held; `MACH_PORT_NULL` once freed.
    var port: mach_port_t { name.withLock { $0 } }

    /// Frees the right; false when it was freed already.
    func drop() -> Bool {
        let taken: mach_port_t = name.withLock { held in
            defer { held = mach_port_t(MACH_PORT_NULL) }
            return held
        }
        guard taken != mach_port_t(MACH_PORT_NULL) else { return false }
        mach_port_deallocate(mach_task_self_, taken)
        return true
    }
}

/// The two QuartzCore SPI selectors ``CEFResizeFence/createFencePort(layer:)`` sends, named at compile time: no object
/// conforms, and each send is behind `responds(to:)`, so an OS without them gets no fence instead of an exception.
@objc private protocol CEFFenceSPI {
    /// `-[CALayer context]`: the `CAContext` of the layer's tree.
    @objc(context) func cmuxContext() -> NSObject?
    /// `-[CAContext createFencePort]`.
    @objc(createFencePort) func cmuxCreateFencePort() -> mach_port_t
}

/// The fork's `done` for a joined page: `context` is a retained ``CEFResizeFenceDone``.
nonisolated let cefResizeFenceDone: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void = { context, presented in
    guard let context else { return }
    let box = Unmanaged<CEFResizeFenceDone>.fromOpaque(context).takeRetainedValue()
    let shown = presented != 0
    // The fork calls on Chromium's UI thread (the main thread); the main run loop runs the block in this same pass.
    CEFLayerHosting.atEndOfTurn { box.run(shown) }
}

/// One page's `done`, kept alive across the C call (``cefResizeFenceDone``).
@MainActor
final class CEFResizeFenceDone {
    private let block: @MainActor (Bool) -> Void
    nonisolated init(_ block: @escaping @MainActor (Bool) -> Void) { self.block = block }
    func run(_ presented: Bool) { block(presented) }
}

extension CEFLayerHosting {
    /// Whether `environment` turns the resize fence on (``resizeFenceAllowed`` reads the process's): only
    /// `CMUX_CEF_RESIZE_FENCE=1`. Unset (the default) or any other value leaves it off.
    nonisolated static func resizeFenceOn(in environment: [String: String]) -> Bool {
        environment["CMUX_CEF_RESIZE_FENCE"] == "1"
    }
}
