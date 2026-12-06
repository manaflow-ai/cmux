import AppKit
@testable import CmuxHomeCore
import Foundation
import ImageIO
import Network
import Testing
import UniformTypeIdentifiers
@testable import MessagesLabHome

/// Pictures of the dev build card for its PR, from the real transcript: a `ChatController` over a loaded
/// conversation in an offscreen window, the real card renderer and the real `HomeDevBuildClient`. A stand-in
/// opener on a free port answers the client the way the dev build opener does (the click's POST, then the
/// download's events), so every frame is the card's own drawing of a real event. Runs only when
/// `CMUX_ACTION_CARD_CAPTURE_DIR` names a folder (a GUI job on a capture host); it writes there:
/// - `before-<look>.png`: the report's link line without the card (the renderer not installed);
/// - `after-<look>.png`: the same report with the card;
/// - `flow-dark.gif` and `flow-NN.png`: the click (a red ring), Opening, the percent climbing, Preparing, Opened;
/// - `gallery.png`: Debug > Action Card Gallery (both looks, every state, light and dark), and `draw-cost.txt`.
@MainActor @Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CMUX_ACTION_CARD_CAPTURE_DIR"] != nil))
struct HomeActionCardCaptureTests {
    static let report = """
        Fixed at the cause: the Gmail rows keep their height at Large text.

        ## [▶ Open dev build](\(HomeActionCardTests.link))

        Check the Gmail rows at Large text.
        """

    let out: URL

    init() throws {
        _ = NSApplication.shared
        HomeMarkdownPolicy.install()
        HomeActionCardRowProvider.install()
        let dir = try #require(ProcessInfo.processInfo.environment["CMUX_ACTION_CARD_CAPTURE_DIR"])
        out = URL(fileURLWithPath: dir, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
    }

    final class NoWake: ChatWakeScheduler {
        func schedule(after seconds: Double, _ action: @escaping @MainActor @Sendable () -> Void) {}
        func cancel() {}
    }

    private func controller(dark: Bool) -> (NSWindow, ChatController) {
        let me = ParticipantID("user_me"), chief = ParticipantID("agent_chief")
        let people = [CmuxHomeCore.Participant(id: me, kind: .human, displayName: "Me"),
                      CmuxHomeCore.Participant(id: chief, kind: .agent, displayName: "Chief", agentClass: .chief)]
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let items = [TranscriptItem(key: IdempotencyKey("k1"), seq: Seq(1), author: chief, parts: [.text(Self.report)],
                                    createdAt: base, delivery: .committed, messageID: MessageID("msg_1"))]
        let summary = ConversationSummary(id: ConversationID("conv_capture"), title: "Chief", participants: people, lastSeq: 1,
                                          createdAt: base, updatedAt: base, readCursors: [:], readCursorTimes: [:])
        var core = ProjectionCore(me: me)
        let (conv, w) = core.install(ConversationID("conv_capture"), items: items, summary: summary)
        let frame = NSRect(x: 0, y: 0, width: 620, height: 340)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let controller = ChatController(host: HostView(frame: frame), wake: NoWake())
        // An offscreen window has no display link: run frame work at once.
        controller.nextFrame = { $0() }
        window.contentView = controller.host
        controller.install(conv, windowStart: w.start, total: w.total)
        settle(controller)
        return (window, controller)
    }

    private func settle(_ controller: ChatController) {
        controller.host.layoutSubtreeIfNeeded()
        controller.demo?.layoutIfNeeded()
        controller.demo?.collection.layoutIfNeeded()
        controller.host.displayIfNeeded()
        CATransaction.flush()
    }

    /// Lets the off-main row measures and row bitmaps land: yields to the main queue until the picture stops
    /// changing (or a bounded number of turns).
    private func landed(_ controller: ChatController) async throws {
        var last = try picture(controller.host).dataProvider?.data as Data?
        var still = 0
        for _ in 0..<4_000 where still < 40 {
            await Task.yield()
            settle(controller)
            let now = try picture(controller.host).dataProvider?.data as Data?
            still = now == last ? still + 1 : 0
            last = now
        }
    }

    /// The first point (scan order) on the card.
    private func cardPoint(_ controller: ChatController) -> CGPoint? {
        let b = controller.host.bounds
        for y in stride(from: b.minY, to: b.maxY, by: 3) {
            for x in stride(from: b.minX, to: b.maxX, by: 3) {
                let p = CGPoint(x: x, y: y)
                guard let hit = controller.demo?.hit(p), case .custom(let c) = hit.row.part,
                      let card = HomeActionCardRowProvider.payload(c) else { continue }
                let local = CGPoint(x: p.x - hit.body.minX, y: p.y - hit.body.minY)
                if HomeActionCardRowProvider.layout(card.style, width: hit.body.width).button.insetBy(dx: 8, dy: 6).contains(local) {
                    return p
                }
            }
        }
        return nil
    }

    /// The view's picture, with a red ring at `ring` (a click).
    private func picture(_ view: NSView, ring: CGPoint? = nil) throws -> CGImage {
        CATransaction.flush()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let shot = try #require(rep.cgImage)
        guard let ring else { return shot }
        let scale = CGFloat(shot.width) / view.bounds.width
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(data: nil, width: shot.width, height: shot.height, bitsPerComponent: 8, bytesPerRow: 0,
                                         space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(shot, in: CGRect(x: 0, y: 0, width: shot.width, height: shot.height))
        ctx.setStrokeColor(CGColor(red: 1, green: 0.2, blue: 0.2, alpha: 1))
        ctx.setLineWidth(2.5 * scale)
        let y = view.isFlipped ? view.bounds.height - ring.y : ring.y
        ctx.strokeEllipse(in: CGRect(x: (ring.x - 11) * scale, y: (y - 11) * scale, width: 22 * scale, height: 22 * scale))
        return try #require(ctx.makeImage())
    }

    private func write(_ images: [CGImage], to name: String, type: UTType, delays: [Double] = []) throws {
        let url = out.appendingPathComponent(name)
        let dest = try #require(CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, images.count, nil))
        if type == .gif {
            CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        }
        for (i, image) in images.enumerated() {
            let delay = delays[checked: i] ?? 0.08
            let props = type == .gif ? [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay]] as CFDictionary : nil
            CGImageDestinationAddImage(dest, image, props)
        }
        #expect(CGImageDestinationFinalize(dest), "\(name) not written")
    }

    @Test func beforeAndAfter() async throws {
        for (dark, look) in [(true, "dark"), (false, "light")] {
            CustomRows.unregister(HomeActionCardRowProvider.kind)
            let (beforeWindow, before) = controller(dark: dark)
            try await landed(before)
            try write([picture(before.host)], to: "before-\(look).png", type: .png)
            withExtendedLifetime(beforeWindow) {}
            HomeActionCardRowProvider.install()
            let (afterWindow, after) = controller(dark: dark)
            try await landed(after)
            #expect(cardPoint(after) != nil, "no card in the \(look) transcript")
            try write([picture(after.host)], to: "after-\(look).png", type: .png)
            withExtendedLifetime(afterWindow) {}
        }
    }

    /// The click, then the opener's events as they come: one frame per state the card shows.
    @Test func clickThenPercentThenOpened() async throws {
        var events = [#"{"installed":false,"state":"absent","tag":"t"}"#, #"{"installed":false,"state":"checking","tag":"t"}"#]
        let total: Int64 = 366_000_000
        for percent in stride(from: 0, through: 100, by: 4) {
            let received = total * Int64(percent) / 100
            events.append(#"{"installed":false,"percent":\#(percent),"receivedBytes":\#(received),"state":"downloading","tag":"t","totalBytes":\#(total)}"#)
        }
        events.append(#"{"installed":false,"percent":100,"receivedBytes":\#(total),"state":"preparing","tag":"t","totalBytes":\#(total)}"#)
        events.append(#"{"installed":true,"state":"ready","tag":"t"}"#)
        let opener = try HomeActionCardTests.FakeOpener(events: events)
        await opener.start()
        defer { opener.listener.cancel() }
        let base = try #require(URL(string: "http://127.0.0.1:\(opener.port)"))
        let client = HomeDevBuildClient(base: base)
        client.openLink = { _ in Issue.record("the card opened a link") }
        let (window, controller) = controller(dark: true)
        try await landed(controller)
        let p = try #require(cardPoint(controller), "no card drawn")
        var frames: [CGImage] = [try picture(controller.host)]
        var delays: [Double] = [1.2]

        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            var finished = false
            client.onChange = {
                controller.applyActionCardStates(client.states)
                self.settle(controller)
                let phase = client.states[HomeActionCardTests.tag]?.phase
                if let frame = try? self.picture(controller.host, ring: frames.count == 1 ? p : nil) {
                    frames.append(frame)
                    delays.append(phase == .ready ? 2.5 : phase == .downloading ? 0.09 : 0.6)
                }
                if phase == .ready, !finished { finished = true; done.resume() }
            }
            controller.actionCardAction = { _ in
                guard let link = URL(string: HomeActionCardTests.link) else { return }
                client.open(HomeActionCardTests.tag, link: link)
            }
            #expect(controller.clickTaker(p) == "an action card")
        }
        client.stop()
        #expect(opener.opens == 1)
        #expect(frames.count >= 20, "frames \(frames.count)")
        try write(frames, to: "flow-dark.gif", type: .gif, delays: delays)
        for (i, frame) in frames.enumerated() where i <= 2 || i == frames.count / 2 || i >= frames.count - 2 {
            try write([frame], to: String(format: "flow-%02d.png", i), type: .png)
        }
        withExtendedLifetime(window) {}
    }

    @Test func gallery() throws {
        let view = HomeActionCardGalleryView(frame: NSRect(x: 0, y: 0, width: 1640, height: 600))
        view.appearance = NSAppearance(named: .darkAqua)
        try write([picture(view)], to: "gallery.png", type: .png)
        try view.measure().write(to: out.appendingPathComponent("draw-cost.txt"), atomically: true, encoding: .utf8)
    }
}
