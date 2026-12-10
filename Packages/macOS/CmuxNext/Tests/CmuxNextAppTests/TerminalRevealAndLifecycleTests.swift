import AppKit
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextBridge
@testable import CmuxNextBrowser
import CmuxNextCompat
import CmuxNextDaemon
@testable import CmuxNextDesign
@testable import CmuxNextLayout
@testable import CmuxNextTerminal
import CmuxNextTestSupport
import IOSurface
import Testing

/// Regression suite for `CMUX-2244`, `CMUX-2245`, `CMUX-2246`, `CMUX-2248`, `O(visible)` hidden browsers,
/// and 50x create/close lifecycle leak checks.
@MainActor
@Suite(.serialized, .closesItsWindows)
struct TerminalRevealAndLifecycleTests {
    /// Verifies `SurfacePresentationPhase` transitions and strict reveal ordering:
    /// `occlusion` wakes BEFORE `scale`, `size`, and `present`.
    @Test func presentationPhaseAndStrictRevealOrdering() throws {
        var tracker = TerminalPresentationTracker()
        #expect(tracker.phase == .detached)
        let initialHold = tracker.beginReveal(targetSize: CGSize(width: 800, height: 500), scale: 2, generation: 1, purged: false)
        #expect(!initialHold)
        tracker.didCommitFrame(size: CGSize(width: 800, height: 500), scale: 2, generation: 1)
        #expect(tracker.phase == .live(committedSize: CGSize(width: 800, height: 500), generation: 1))
        #expect(!tracker.needsRevealRedraw(for: CGSize(width: 800, height: 500), scale: 2))
        #expect(tracker.needsRevealRedraw(for: CGSize(width: 900, height: 500), scale: 2))
        #expect(tracker.needsRevealRedraw(for: CGSize(width: 800, height: 500), scale: 1))

        tracker.didHide(pendingForcedReport: false, resendsGrid: false)
        #expect(tracker.phase == .parked(lastCommittedSize: CGSize(width: 800, height: 500), pendingForcedReport: false, resendsGrid: false))
        let unchangedHold = tracker.beginReveal(targetSize: CGSize(width: 800, height: 500), scale: 2, generation: 1, purged: false)
        #expect(!unchangedHold)
        let resizedHold = tracker.beginReveal(targetSize: CGSize(width: 900, height: 500), scale: 2, generation: 2, purged: false)
        #expect(resizedHold)
        let purgedHold = tracker.beginReveal(targetSize: CGSize(width: 800, height: 500), scale: 2, generation: 3, purged: true)
        #expect(purgedHold)

        let drew = WindowDrawPolicy.drawsWhenOccluded
        WindowDrawPolicy.drawsWhenOccluded = true
        defer { WindowDrawPolicy.drawsWhenOccluded = drew }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 420), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let io = ScriptedTerminalIO()
        defer { io.finish() }
        let session = TerminalSession(io: io, initialFrame: NSRect(x: 0, y: 0, width: 640, height: 420), initialScale: 2)
        defer { session.close() }
        let surface = session.surfaceView
        try #require(surface.surface != nil, "libghostty created no surface")
        session.view.isHidden = true
        window.contentView = session.view
        session.view.isHidden = false
        #expect(surface.presentation.revealSequence == ["occlusion", "scale", "size", "present"],
                "reveal ran out of order: \(surface.presentation.revealSequence)")
    }

    /// Cold visible attach with `claimsOnAttach: true` opens at exact `targetSize` and settles with 0 `.claim`
    /// jump when snapshot matches; default `claimsOnAttach: false` still emits `.claim`; hidden `attachAhead`
    /// sends `size: nil` so prewarm never resizes the PTY.
    @Test func coldTargetSizeAttachHasZeroClaimJumpAndHiddenAttachAheadSendsNilSize() {
        let target = CellSize(cols: 132, rows: 41)
        var visibleMachine = TerminalAttachMachine<Int>(
            initialSize: CellSize(cols: 80, rows: 24), targetSize: target, visible: true, claimsOnAttach: true
        )
        let startEffects = visibleMachine.reduce(.start)
        let openedSize: CellSize?? = startEffects.compactMap {
            if case .open(_, let size) = $0 { return size }
            return nil
        }.first
        #expect(openedSize == .some(target), "visible cold attach must send exact targetSize, got \(String(describing: openedSize))")

        _ = visibleMachine.reduce(.opened(1, attempt: 1))
        _ = visibleMachine.reduce(.gridAnnounced(1, target))
        let afterReplay = visibleMachine.reduce(.replayDelivered(1))
        let claimCount = afterReplay.filter { if case .claim = $0 { return true }; return false }.count
        #expect(claimCount == 0, "matching replay with claimsOnAttach must not emit a redundant follow-up .claim: \(afterReplay)")
        #expect(visibleMachine.claimed, "claimsOnAttach machine must mark claimed when replay matches target")

        var unclaimedMachine = TerminalAttachMachine<Int>(
            initialSize: CellSize(cols: 80, rows: 24), targetSize: target, visible: true
        )
        _ = unclaimedMachine.reduce(.start)
        _ = unclaimedMachine.reduce(.opened(2, attempt: 1))
        _ = unclaimedMachine.reduce(.gridAnnounced(2, target))
        let unclaimedAfterReplay = unclaimedMachine.reduce(.replayDelivered(2))
        let unclaimedClaims = unclaimedAfterReplay.filter { if case .claim = $0 { return true }; return false }.count
        #expect(unclaimedClaims == 1, "without claimsOnAttach, matching replay must still claim geometry: \(unclaimedAfterReplay)")

        var hiddenMachine = TerminalAttachMachine<Int>(
            initialSize: CellSize(cols: 80, rows: 24), targetSize: target, visible: false, claimsOnAttach: true
        )
        let hiddenEffects = hiddenMachine.reduce(.start)
        let hiddenOpenedSize: CellSize?? = hiddenEffects.compactMap {
            if case .open(_, let size) = $0 { return size }
            return nil
        }.first
        #expect(hiddenOpenedSize == .some(nil), "hidden attachAhead must send size: nil to avoid resizing PTY")
    }

    /// `TerminalHostView` zero-copy `PaneFirstPaintGated` holds 0 ms when size is unchanged and
    /// holds up to 100 ms when target size/scale changed while parked (once it has shown a frame:
    /// before its first one it waits as a page that never painted, `TerminalAwaitsItsFirstFrameTests`); `TerminalFrameHold` keeps
    /// no pre-content deadline on cold attach holds and schedules a bounded deadline on warm purged-reveal holds.
    @Test func terminalHostPaintGateAndFrameHoldContracts() throws {
        let io = ScriptedTerminalIO()
        defer { io.finish() }
        let session = TerminalSession(io: io, initialFrame: NSRect(x: 0, y: 0, width: 640, height: 400), initialScale: 2)
        defer { session.close() }
        let host = session.view

        if session.surfaceView.surface != nil {
            #expect(host.awaitsFirstPaint && host.neverPainted && host.paintHoldLimit == nil, "no frame yet: it waits for its first, as long as a page does")
        }
        session.surfaceView.bridge.takeUnretainedValue().presents.contentsParsed(inFlight: 0) // its first contents are parsed
        session.surfaceView.bridge.takeUnretainedValue().presents.record(
            TerminalPresents.Present(widthPixels: 1280, heightPixels: 800, reason: .resize, sequence: 1, hostTime: 1))
        #expect(!host.neverPainted && host.paintHoldLimit == .milliseconds(100))
        session.surfaceView.presentation.didCommitFrame(size: CGSize(width: 640, height: 400), scale: 2, generation: 1)
        host.prepareTargetForHoldCheck(targetRect: NSRect(x: 0, y: 0, width: 640, height: 400), scale: 2)
        #expect(!host.awaitsFirstPaint, "unchanged size and scale must have 0 ms hold")

        host.prepareTargetForHoldCheck(targetRect: NSRect(x: 0, y: 0, width: 900, height: 500), scale: 2)
        #expect(host.awaitsFirstPaint, "changed target size must gate first paint up to 100 ms")
        host.clearPendingRevealTarget()
        #expect(!host.awaitsFirstPaint, "clearPendingRevealTarget must drop transient target once show finishes")

        host.prepareTargetForHoldCheck(targetRect: NSRect(x: 0, y: 0, width: 900, height: 500), scale: 2)
        var callbackFired = false
        host.whenFirstPainted { callbackFired = true }
        session.surfaceView.flushRevealRedraws()
        #expect(callbackFired, "flushRevealRedraws must resolve pending paint callbacks")
        host.clearPendingRevealTarget()

        let image = try #require(CGContext(data: nil, width: 2, height: 2, bitsPerComponent: 8, bytesPerRow: 8,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage())
        session.frameHold.begin(lastFrame: .image(image), over: session.surfaceView, in: host)
        #expect(session.frameHold.isHolding)
        #expect(!session.frameHold.hasDeadline, "cold awaiting-content hold must keep no pre-content deadline")
        session.frameHold.end()
        #expect(!session.frameHold.isHolding)

        session.frameHold.begin(lastFrame: .image(image), over: session.surfaceView, in: host, deadline: TerminalFrameHold.limit)
        #expect(session.frameHold.isHolding)
        #expect(session.frameHold.hasDeadline, "warm purged-reveal explicit deadline must schedule a bounded deadline")
        session.frameHold.end()
        #expect(!session.frameHold.isHolding)
    }

    /// Probing `isVolatileFramePurged` must use `kIOSurfacePurgeableKeepCurrent` so it never mutates
    /// `purgeableEmpty -> nonVolatile` and masks subsequent `reclaim()` purged-frame recovery.
    @Test func nonMutatingIsPurgedProbePreservesPurgeableEmptyStateForReclaim() throws {
        let props: [IOSurfacePropertyKey: Any] = [
            .width: 4, .height: 4, .bytesPerElement: 4, .bytesPerRow: 16, .allocSize: 64,
        ]
        let surface = try #require(IOSurface(properties: props))
        var old: UInt32 = 0
        IOSurfaceSetPurgeable(unsafeBitCast(surface, to: IOSurfaceRef.self), IOSurface.purgeableEmpty, &old)
        #expect(surface.isPurged, "non-mutating probe must report purgeableEmpty as purged")
        #expect(surface.isPurged, "repeated probing must preserve purgeableEmpty state")

        let io = ScriptedTerminalIO()
        defer { io.finish() }
        let session = TerminalSession(io: io, initialFrame: NSRect(x: 0, y: 0, width: 640, height: 400), initialScale: 2)
        defer {
            session.surfaceView.volatileFrame = nil
            session.close()
        }
        session.surfaceView.volatileFrame = surface
        #expect(session.surfaceView.isVolatileFramePurged, "isVolatileFramePurged must detect purged surface")
        #expect(!surface.reclaim(), "reclaim() after isVolatileFramePurged must still report false (.purged)")
    }

    /// Verifies `CMUX-2248` lightweight pools and `sideSlidePageHold` default.
    @Test func lightweightPoolsAndSideSlidePageHoldDefaults() throws {
        let key = "CmuxNextSideSlidePageHold"
        let prior = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        defer {
            if let prior { UserDefaults.standard.set(prior, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
        }
        #expect(DesignSettings().sideSlidePageHold == true, "sideSlidePageHold should default to true")

        let gb: UInt64 = 1 << 30
        #expect(WarmSetBudget.forMemory(physicalBytes: 8 * gb, pressure: .normal).terminalCapacity == 4)
        #expect(WarmSetBudget.forMemory(physicalBytes: 16 * gb, pressure: .normal).terminalCapacity == 5)
        #expect(WarmSetBudget.forMemory(physicalBytes: 64 * gb, pressure: .normal).terminalCapacity == 8)
        #expect(WarmSetBudget.forMemory(physicalBytes: 64 * gb, pressure: .warning).terminalCapacity == 2)
        #expect(WarmSetBudget.forMemory(physicalBytes: 64 * gb, pressure: .critical).terminalCapacity == 0)
        #expect(ParkedWorkspaceBudget.standard.capacity == 8)
        #expect(TerminalLastFrames.capacity(warm: 8, physicalBytes: 128 * gb) == 40)
    }

    /// Strict `O(visible)` hidden-browser and hidden-terminal discipline: resizing a window with
    /// 20 hidden terminals and 10 hidden browsers performs 0 background resizes until revealed.
    @Test func hiddenTerminalsAndBrowsersDoZeroWorkOnWindowResizeUntilRevealed() {
        let drew = WindowDrawPolicy.drawsWhenOccluded
        WindowDrawPolicy.drawsWhenOccluded = true
        defer { WindowDrawPolicy.drawsWhenOccluded = drew }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 600), styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.closeAfterTest() }
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 600))
        window.contentView = root

        let hiddenGroup = NSView(frame: root.bounds)
        hiddenGroup.autoresizingMask = [.width, .height]
        hiddenGroup.isHidden = true
        root.addSubview(hiddenGroup)

        var hiddenSessions: [(TerminalSession, ScriptedTerminalIO)] = []
        for _ in 0..<20 {
            let io = ScriptedTerminalIO()
            let session = TerminalSession(io: io, initialFrame: NSRect(x: 0, y: 0, width: 400, height: 300), initialScale: 2)
            session.view.autoresizingMask = [.width, .height]
            hiddenGroup.addSubview(session.view)
            hiddenSessions.append((session, io))
        }
        defer { hiddenSessions.forEach { $0.0.close(); $0.1.finish() } }
        let initialGens = hiddenSessions.map { $0.0.surfaceView.frameOwnership.resizeGeneration }

        var webKitContainers: [(WebKitPageContainer, NSView)] = []
        var cefContainers: [CEFTabContentView] = []
        for _ in 0..<10 {
            let page = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            let wk = WebKitPageContainer(page: page)
            wk.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            wk.autoresizingMask = [.width, .height]
            hiddenGroup.addSubview(wk)
            webKitContainers.append((wk, page))

            let cef = CEFTabContentView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
            cef.autoresizingMask = [.width, .height]
            hiddenGroup.addSubview(cef)
            cefContainers.append(cef)
        }

        // Resize the root 3 times while ancestor is hidden.
        for width in [1050, 1200, 1350] {
            root.frame = NSRect(x: 0, y: 0, width: width, height: 750)
            root.layoutSubtreeIfNeeded()
        }

        let finalGens = hiddenSessions.map { $0.0.surfaceView.frameOwnership.resizeGeneration }
        #expect(finalGens == initialGens, "hidden terminals queued GPU resizes while ancestor was hidden")
        for (_, page) in webKitContainers {
            #expect(page.frame.size == CGSize(width: 400, height: 300), "hidden WebKit page resized to \(page.frame.size)")
        }
        for cef in cefContainers {
            #expect(cef.layoutContentInvocationCount == 0, "hidden CEF container ran layoutContent \(cef.layoutContentInvocationCount) times")
        }

        // Revealing catches up cleanly in one pass.
        hiddenGroup.isHidden = false
        root.layoutSubtreeIfNeeded()
        #expect(hiddenSessions[0].0.surfaceView.frameOwnership.resizeGeneration > initialGens[0],
                "revealed terminal must catch up on deferred resize")
        #expect(webKitContainers[0].1.frame.size == webKitContainers[0].0.bounds.size)
        #expect(cefContainers[0].layoutContentInvocationCount >= 1)
    }

    /// 50x create/close cycle leak test verifying 0 leaked sessions, surfaces, monitors, holds, layout roots, or CEF hosts.
    @Test func fiftyCreateCloseCyclesLeakZeroTerminalAndPaintHoldInstances() {
        final class EmptyProvider: LayoutPaneContentProvider {
            func makeContentView(for pane: LayoutPaneID) -> NSView { NSView() }
        }
        struct WeakRefs {
            weak var session: TerminalSession?
            weak var surface: TerminalSurfaceView?
            weak var monitor: TerminalModifierMonitor?
            weak var hold: PanePaintHold?
            weak var layout: LayoutRootView?
            weak var cefHost: CEFHostView?
        }

        var refs: [WeakRefs] = []
        for cycle in 0..<50 {
            autoreleasepool {
                let io = ScriptedTerminalIO()
                let session = TerminalSession(io: io, initialFrame: NSRect(x: 0, y: 0, width: 640, height: 400), initialScale: 2)
                let monitor = TerminalModifierMonitor { _ in }
                monitor.install()
                let hold = PanePaintHold(owner: "test.leak-cycle")
                let container = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
                let outgoing = NSView(frame: container.bounds)
                container.addSubview(outgoing)
                session.surfaceView.presentation.didCommitFrame(size: CGSize(width: 400, height: 300), scale: 2, generation: 1)
                session.view.prepareTargetForHoldCheck(targetRect: container.bounds, scale: 2)
                hold.begin(outgoing: outgoing, incoming: session.view, in: container, release: { _ in })
                let provider = EmptyProvider()
                let layout = LayoutRootView(model: LayoutModel(), contentProvider: provider)
                let cefHost = CEFHostView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
                refs.append(WeakRefs(session: session, surface: session.surfaceView, monitor: monitor, hold: hold, layout: layout, cefHost: cefHost))
                if cycle.isMultiple(of: 2) { monitor.remove() }
                hold.cancel()
                session.view.clearPendingRevealTarget()
                session.close()
                io.finish()
            }
        }
        CFRunLoopRunInMode(.defaultMode, 0, true)

        #expect(refs.allSatisfy { $0.session == nil }, "leaked \(refs.filter { $0.session != nil }.count) TerminalSession(s)")
        #expect(refs.allSatisfy { $0.surface == nil }, "leaked \(refs.filter { $0.surface != nil }.count) TerminalSurfaceView(s)")
        #expect(refs.allSatisfy { $0.monitor == nil }, "leaked \(refs.filter { $0.monitor != nil }.count) TerminalModifierMonitor(s)")
        #expect(refs.allSatisfy { $0.hold == nil }, "leaked \(refs.filter { $0.hold != nil }.count) PanePaintHold(s)")
        #expect(refs.allSatisfy { $0.layout == nil }, "leaked \(refs.filter { $0.layout != nil }.count) LayoutRootView(s)")
        #expect(refs.allSatisfy { $0.cefHost == nil }, "leaked \(refs.filter { $0.cefHost != nil }.count) CEFHostView(s)")
    }
}
