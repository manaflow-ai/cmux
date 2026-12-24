#if DEBUG
import AppKit
import CmuxNextDesign
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Covers native macOS pane loading, move covers, reload covers, and document covers:
/// - Parked New Tab spares with an omnibar row keep their exact sub-rect cover across `coverMove` and split prefetch.
/// - DocumentCover and ReloadCover preserve 1:1 `wholeScale` `.topLeft` rendering, half-point pane sizes, and live theme updates.
/// - ReloadCover ignores late paint reports from the outgoing document and resets settle state on back-to-back reloads.
/// - WebKit `hideMovedPage` waits for an owed New Tab frame and atomically clears its cover on deadline or frame.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneCoverHandoffTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    private final class RecordingMoveCoverHost: NSView, AgentPaneMoveCoverHost {
        var launchImageView: NSView?
        var launchImageInvokesResizeCallback = true
        var onLaunchImageCleared: (() -> Void)?
        var shown: [(image: NSImage, place: CGRect?, paneSize: CGSize?)] = []
        var clearCount = 0

        func showLaunchImage(_ image: NSImage, at place: CGRect?, limit _: Duration) {
            showLaunchImage(image, at: place, paneSize: nil, limit: .seconds(3))
        }

        func showLaunchImage(_ image: NSImage, at place: CGRect?, paneSize: CGSize?, limit _: Duration) {
            shown.append((image, place, paneSize))
            let cover = NSView(frame: bounds)
            addSubview(cover, positioned: .below, relativeTo: nil)
            launchImageView = cover
        }

        func clearLaunchImage(ifShowing image: NSView) {
            guard launchImageView === image else { return }
            clearCount += 1
            image.removeFromSuperview()
            launchImageView = nil
            let cleared = onLaunchImageCleared
            onLaunchImageCleared = nil
            cleared?()
        }
    }

    private static func bitmapImage(pixelsWide: Int, pixelsHigh: Int, size: NSSize) throws -> NSImage {
        let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixelsWide, pixelsHigh: pixelsHigh,
                                                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    private static func makePane(newTab: AgentPaneNewTab? = nil, sessionId: String? = "s-handoff",
                                 size: NSSize = NSSize(width: 480, height: 360),
                                 pageHost: Bool = true) throws -> (AgentPaneView, NSWindow) {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page)
        let model = AgentPaneModel(host: NoHost(), sessionId: newTab == nil ? sessionId : nil, newTab: newTab)
        let view = try #require(AgentPaneView(model: model, source: .bundled(file), pageHost: pageHost, testRoot: true, chromium: nil))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        view.frame = NSRect(origin: .zero, size: size)
        window.contentView = view
        window.orderFrontRegardless()
        view.layoutSubtreeIfNeeded()
        return (view, window)
    }

    /// Parked New Tab spares attach an omnibar row (`picture.page.origin.y > 0`), so `fillsItsPane` is false.
    /// `coverMove` must preserve the spare's sub-rect picture and pass its `page` rect and `paneSize` to the host
    /// rather than discarding it and logging `newTab.cover.none`.
    @Test func coverMovePreservesOmnibarRowPictureAndPaneSize() async throws {
        let size = NSSize(width: 713, height: 529)
        let barHeight: CGFloat = 36
        let screen = AgentPaneNewTab(kind: .agent, cwd: "/cover-move/omnibar-\(UUID().uuidString)")
        let (view, window) = try Self.makePane(newTab: screen, size: size, pageHost: false)
        defer {
            view.redraw.snapshotOverride = { nil }
            view.redraw.nextFrameOverride = nil
            view.close()
            window.close()
        }
        view.topBar.set(NSView(), height: { barHeight })
        view.layoutSubtreeIfNeeded()
        let contentArea = view.pictureArea
        try #require(contentArea.origin.y == barHeight && contentArea.height == size.height - barHeight)

        let shared = AgentPaneNewTabFrame.shared
        shared.pageMade(view.model)
        let snapshot = try Self.bitmapImage(pixelsWide: Int(contentArea.width) * 2, pixelsHigh: Int(contentArea.height) * 2, size: contentArea.size)
        view.redraw.snapshotOverride = { snapshot }
        let generationBefore = shared.generation
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() }
        }
        guard shared.generation == generationBefore else { return }

        let hostWindow = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.appearance = NSAppearance(named: .darkAqua)
        defer { hostWindow.close() }
        let host = RecordingMoveCoverHost(frame: NSRect(origin: .zero, size: size))
        hostWindow.contentView = host

        var frameWaiters: [() -> Void] = []
        view.redraw.nextFrameOverride = { frameWaiters.append($0) }
        var marks: [String] = []
        view.coverMove(in: host, size: size, limit: .seconds(3)) { marks.append($0) }

        #expect(marks.contains("newTab.cover.own"), "omnibar-row spare picture was dropped: \(marks)")
        try #require(host.shown.count == 1)
        #expect(host.shown[0].image === snapshot)
        #expect(host.shown[0].place == contentArea, "cover picture was not placed below the omnibar row")
        #expect(host.shown[0].paneSize == size, "cover did not forward paneSize for resize matching")

        // A second spare without its own remembered picture still falls back to `AgentPaneNewTabFrame.shared.picture`.
        let host2 = RecordingMoveCoverHost(frame: NSRect(origin: .zero, size: size))
        hostWindow.contentView = host2
        var marks2: [String] = []
        view.coverMove(in: host2, size: size, limit: .seconds(3)) { marks2.append($0) }
        #expect(marks2.contains("newTab.cover"), "shared omnibar-row picture was skipped: \(marks2)")
        try #require(host2.shown.count == 1)
        #expect(host2.shown[0].place == contentArea)
        #expect(host2.shown[0].paneSize == size)
    }

    /// Split prefetch starts when the full-pane New Tab picture was captured under an omnibar row (`!fillsItsPane`).
    @Test func splitPrefetchStartsWithOmnibarRowFullPicture() throws {
        let full = CGSize(width: 901, height: 641)
        let split = CGSize(width: 450, height: 641)
        let screen = AgentPaneNewTab(kind: .agent, cwd: "/split-prefetch/\(UUID().uuidString)")
        let (view, window) = try Self.makePane(newTab: screen, size: full, pageHost: false)
        defer { view.close(); window.close() }
        let parking = PageOffscreenParking()
        parking.appearance = NSAppearance(named: .darkAqua) // out of the window, whose look the page had
        parking.fit(to: full)
        parking.addSubview(view)
        view.frame = parking.bounds

        let frames = AgentPaneNewTabFrame()
        let area = CGRect(x: 0, y: 36, width: full.width, height: full.height - 36)
        let picture = AgentPagePicture(image: NSImage(size: area.size), page: area, pane: full)
        #expect(!picture.fillsItsPane)
        frames.store(picture, appearance: .darkAqua, generation: frames.generation, screen: screen)

        let prefetch = AgentPaneSplitPrefetch()
        let started = prefetch.start(
            view: view, parking: parking, covers: AgentPaneSpareCovers(), frames: frames,
            appearance: .darkAqua, generation: frames.generation, full: full, plan: [split, full],
            attempt: ["test"], valid: { true }, finished: {}
        )
        #expect(started, "split prefetch refused an omnibar-row full picture")
        prefetch.cancel()
    }

    /// Half-point split panes (`459.5`) keep whole-point captures (`459.0`), render at 1:1 `wholeScale` `.topLeft`,
    /// and drop a mismatched-appearance picture when theme/appearance flips while covered.
    @Test func documentCoverMatchesHalfPointSizeDrawsWholeScaleAndFollowsTheme() async throws {
        #expect(AgentPagePicture.sameSize(CGSize(width: 459, height: 359), CGSize(width: 459.5, height: 359.5)))
        #expect(!AgentPagePicture.sameSize(CGSize(width: 459, height: 359), CGSize(width: 460, height: 359)))

        let paneSize = NSSize(width: 459.5, height: 359.5)
        let (view, window) = try Self.makePane(size: paneSize)
        defer { view.page?.close(); window.close() }
        // A window's content is whole points: the half-point pane is a split inside it.
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 920, height: 720))
        window.setContentSize(content.frame.size)
        window.contentView = content
        content.addSubview(view)
        view.frame = NSRect(origin: .zero, size: paneSize)
        view.layoutSubtreeIfNeeded()
        try #require(view.bounds.size == paneSize)
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        try #require(view.model.hasPainted)

        // Whole-point Chromium/WebKit capture for a half-point pane (`abs == 0.5`).
        let capture = try Self.bitmapImage(pixelsWide: 918, pixelsHigh: 718, size: NSSize(width: 459, height: 359))
        view.documentCover.takePicture = { _ in capture }
        view.rememberLastFrame(fresh: true)
        let deadline = ContinuousClock.now + .seconds(2)
        while view.documentCover.frame == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(view.documentCover.frame != nil, "half-point pane dropped its whole-point cover capture")

        view.documentWillChange(.reload)
        #expect(view.documentCover.isShown && view.documentCover.showsPicture)
        #expect(view.documentCover.view.layer?.contentsGravity == .topLeft)
        #expect(view.documentCover.view.layer?.contentsScale == 2)

        // A 0.5pt layout rounding wobble keeps the cover picture.
        view.layOutDocumentCover(NSRect(x: 0, y: 0, width: 459, height: 359))
        #expect(view.documentCover.showsPicture)

        // Switching the window to light appearance while covered drops the dark picture and shows the loading state.
        window.appearance = NSAppearance(named: .aqua)
        view.themeLoadingState(view.themeTokens)
        #expect(!view.documentCover.showsPicture, "dark cover picture remained over a light window")
        #expect(view.documentCover.view.layer?.contents == nil)
    }

    /// `reloadUnderCover` must not dismiss its cover on a late `pane.painted` from the outgoing document,
    /// must reset partial-frame settle state on a second reload, and must render at 1:1 `wholeScale` `.topLeft`.
    @Test func reloadCoverWaitsForCommittedDocumentAndResetsSettleOnSecondReload() async throws {
        let size = NSSize(width: 480, height: 360)
        let (view, window) = try Self.makePane(size: size)
        defer {
            view.redraw.nextFrameOverride = nil
            view.page?.close()
            window.close()
        }
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted"]))
        try #require(view.model.hasPainted && view.coversNextReload)

        let capture = try Self.bitmapImage(pixelsWide: 960, pixelsHigh: 720, size: size)
        view.snapshotPage = { capture }
        var frameWaiters: [() -> Void] = []
        view.redraw.nextFrameOverride = { frameWaiters.append($0) }

        var reloads = 0
        view.reloadUnderCover(cause: .webUpdate) { reloads += 1 }
        let deadline = ContinuousClock.now + .seconds(2)
        while view.reloadCover == nil, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        let cover = try #require(view.reloadCover)
        #expect(reloads == 1)
        #expect(cover.layer?.contentsGravity == .topLeft)
        #expect(cover.layer?.contentsScale == 2)

        // Late paint report from the outgoing document (before commit) must NOT drop the cover.
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": true]]))
        #expect(frameWaiters.isEmpty, "outgoing document paint scheduled cover dismissal before commit")
        #expect(view.reloadCover === cover)

        // New document #1 commits and reports a partial frame; cover arms settle timer.
        view.documentWillChange(.committed)
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": false]]))
        #expect(cover.sawPartialFrame)
        #expect(view.reloadCover === cover)

        // Second reload arrives before reload #1 settles: settle state & commit gate must reset.
        view.reloadUnderCover(cause: .webUpdate) { reloads += 1 }
        #expect(reloads == 2)
        #expect(!cover.sawPartialFrame, "second reload kept stale sawPartialFrame from first reload")

        // A late settled paint from reload #1 (before reload #2 commits) must NOT drop the cover.
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": true]]))
        #expect(frameWaiters.isEmpty, "reload #1 settled paint dropped reload #2 cover before reload #2 committed")
        #expect(view.reloadCover === cover)

        // Once reload #2 commits and paints settled, the cover drops on the next presentation frame.
        view.documentWillChange(.committed)
        _ = await view.model.respond(to: AgentPaneRequest(body: ["method": "pane.painted", "params": ["settled": true]]))
        #expect(frameWaiters.count == 1)
        #expect(view.reloadCover === cover, "reload cover dropped before next presentation frame")
        frameWaiters.removeFirst()()
        #expect(view.reloadCover == nil)
    }

    /// `hideMovedPage` waits for a WebKit owed New Tab frame before revealing, and invokes `drawn` once
    /// atomically even when the deadline fires before `afterNextFrame`.
    @Test func OLDhideMovedPageWaitsForWebKitOwedFrameAndClearsOnDeadline() async throws {
        let size = NSSize(width: 600, height: 420)
        let here = AgentPaneNewTab(kind: .agent, cwd: "/webkit-owed/here-\(UUID().uuidString)")
        let there = AgentPaneNewTab(kind: .agent, cwd: "/webkit-owed/there-\(UUID().uuidString)")
        let (view, window) = try Self.makePane(newTab: here, size: size, pageHost: false)
        defer {
            view.redraw.nextFrameOverride = nil
            view.close()
            window.close()
        }
        view.model.hasHandshake = true
        view.model.markPainted()
        var frameWaiters: [() -> Void] = []
        view.redraw.nextFrameOverride = { frameWaiters.append($0) }
        view.model.newTabOwedFrame.trustRead = { $0() }

        #expect(view.prepareNewTab(there))
        try #require(view.owesNewTabFrame && frameWaiters.count == 1)

        var drawnCount = 0
        view.hideMovedPage(limit: .seconds(5), overPicture: true, requiringFrame: true) { drawnCount += 1 }
        #expect(view.pageContent.alphaValue == 0)
        // Only the owed-frame wait is queued; hideMovedPage must not attach onto frame 1.
        #expect(frameWaiters.count == 1)
        frameWaiters.removeFirst()() // owed frame 1 -> queues owed frame 2
        #expect(view.owesNewTabFrame && drawnCount == 0 && view.pageContent.alphaValue == 0)
        #expect(frameWaiters.count == 1)
        frameWaiters.removeFirst()() // owed frame 2 pays debt -> queues reveal frame
        #expect(!view.owesNewTabFrame && drawnCount == 0 && view.pageContent.alphaValue == 0)
        #expect(frameWaiters.count == 1)
        frameWaiters.removeFirst()() // post-debt presentation frame reveals atomically
        #expect(drawnCount == 1 && view.pageContent.alphaValue == 1)

        // Deadline fallback: reveals and calls `drawn` once even when `afterNextFrame` stalls, and a late frame is ignored.
        var deadlineDrawn = 0
        view.hideMovedPage(limit: .milliseconds(40), overPicture: true) { deadlineDrawn += 1; DispatchQueue.main.async { view.documentWillChange(.committed) } }
        #expect(view.pageContent.alphaValue == 0 && frameWaiters.count == 1)
        let wait = ContinuousClock.now + .seconds(2)
        while deadlineDrawn == 0, ContinuousClock.now < wait { try await Task.sleep(for: .milliseconds(10)) }
        #expect(deadlineDrawn == 1 && view.pageContent.alphaValue == 1)
        frameWaiters.removeFirst()()
        #expect(deadlineDrawn == 1, "late afterNextFrame ran drawn callback a second time")
    }

    /// `hideMovedPage` waits for a WebKit owed New Tab frame before revealing, and invokes `drawn` once
    /// atomically even when the deadline fires before `afterNextFrame`.
    @Test func hideMovedPageWaitsForWebKitOwedFrameAndClearsOnDeadline() async throws {
        let size = NSSize(width: 600, height: 420)
        let here = AgentPaneNewTab(kind: .agent, cwd: "/webkit-owed/here-\(UUID().uuidString)")
        let there = AgentPaneNewTab(kind: .agent, cwd: "/webkit-owed/there-\(UUID().uuidString)")
        let (view, window) = try Self.makePane(newTab: here, size: size, pageHost: false)
        defer {
            view.redraw.nextFrameOverride = nil
            view.close()
            window.close()
        }
        view.model.hasHandshake = true
        view.model.markPainted()
        var frameWaiters: [() -> Void] = []
        view.redraw.nextFrameOverride = { frameWaiters.append($0) }
        view.model.newTabOwedFrame.trustRead = { $0() }

        #expect(view.prepareNewTab(there))
        try #require(view.owesNewTabFrame && frameWaiters.count == 1)

        var drawnCount = 0
        view.hideMovedPage(limit: .seconds(5), overPicture: true, requiringFrame: true) { drawnCount += 1 }
        #expect(view.pageContent.alphaValue == 0)
        // Only the owed-frame wait is queued; hideMovedPage must not attach onto frame 1.
        #expect(frameWaiters.count == 1)
        frameWaiters.removeFirst()() // owed frame 1 -> queues owed frame 2
        #expect(view.owesNewTabFrame && drawnCount == 0 && view.pageContent.alphaValue == 0)
        #expect(frameWaiters.count == 1)
        frameWaiters.removeFirst()() // owed frame 2 pays debt -> queues reveal frame
        #expect(!view.owesNewTabFrame && drawnCount == 0 && view.pageContent.alphaValue == 0)
        #expect(frameWaiters.count == 1)
        frameWaiters.removeFirst()() // post-debt presentation frame reveals atomically
        #expect(drawnCount == 1 && view.pageContent.alphaValue == 1)

        // Deadline fallback: reveals and calls `drawn` once even when `afterNextFrame` stalls, and a late frame is ignored.
        // The alpha is read inside `drawn`: this pane loads a real page, and its document may commit any time after,
        // which rightly covers the page again.
        var deadlineDrawn = 0
        var alphaAsDrawn: CGFloat?
        await withCheckedContinuation { (reveal: CheckedContinuation<Void, Never>) in
            view.hideMovedPage(limit: .milliseconds(40), overPicture: true) {
                deadlineDrawn += 1
                guard deadlineDrawn == 1 else { return }
                alphaAsDrawn = view.pageContent.alphaValue
                reveal.resume()
                DispatchQueue.main.async { view.documentWillChange(.committed) }
            }
            #expect(view.pageContent.alphaValue == 0 && frameWaiters.count == 1)
        }
        #expect(deadlineDrawn == 1 && alphaAsDrawn == 1)
        frameWaiters.removeFirst()()
        #expect(deadlineDrawn == 1, "late afterNextFrame ran drawn callback a second time")
    }
}
#endif
