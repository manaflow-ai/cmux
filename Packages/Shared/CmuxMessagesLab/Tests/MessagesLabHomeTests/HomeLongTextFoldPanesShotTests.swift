import AppKit
@testable import CmuxHomeCore
import Foundation
import ImageIO
import Testing
@testable import MessagesLabHome

/// The pictures of a long message's fold in two panes on one chat (the before and after shots of the fold-panes PR):
/// pane A on the left, pane B on the right, each window as the window server composites it. Written to
/// `.build/fold-panes-shots/` (the GUI-host step returns them). Only with `CMUX_WINDOW_CAPTURE` on a Mac with a
/// logged-in screen.
@MainActor @Suite(.serialized) struct HomeLongTextFoldPanesShotTests {
    static let size = NSSize(width: 700, height: 900) // (pane B's window: 700 wide)

    private static var out: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build/fold-panes-shots", isDirectory: true)
    }

    /// 1: both panes folded, the band in view. 2: pane A clicked "Show all N lines". Then, with pane B hidden while
    /// pane A expands the message, 3: pane B shown again.
    @Test(.enabled(if: HomeLongThreadRootTests.windowCapture, "set CMUX_WINDOW_CAPTURE on a GUI host to write the shots"))
    func twoPanesBeforeAndAfterShowAll() async throws {
        try? FileManager.default.removeItem(at: Self.out)
        try FileManager.default.createDirectory(at: Self.out, withIntermediateDirectories: true)
        let pin = MessagesLabHomeView.reduceMotionOverride
        MessagesLabHomeView.reduceMotionOverride = true
        RowCell.synchronousBitmaps = true
        defer { RowCell.synchronousBitmaps = false; MessagesLabHomeView.reduceMotionOverride = pin }

        do {
            let (r, b, text) = try await panes()
            defer { b.stop(); r.stop() }
            try shoot(r, b, "1-folded.png")
            let demoA = try #require(r.view.controller.demo)
            let idA = try id(demoA, text)
            defer { LongTextFold.collapse(idA) }
            let took = demoA.longTextBandHit(try band(demoA, text))
            #expect(took, "pane A's band took no click")
            await settle(r, b)
            try shoot(r, b, "2-after-show-all.png")
        }
        do {
            let (r, b, text) = try await panes()
            defer { b.stop(); r.stop() }
            let demoA = try #require(r.view.controller.demo)
            let idA = try id(demoA, text)
            defer { LongTextFold.collapse(idA) }
            b.view.isHidden = true
            let took = demoA.longTextBandHit(try band(demoA, text))
            #expect(took, "pane A's band took no click")
            await settle(r, b)
            b.view.isHidden = false
            await settle(r, b)
            try shoot(r, b, "3-hidden-then-shown.png")
        }
    }

    /// The rig (pane A) and a second pane (B) over its store, side by side on screen, each scrolled so the long
    /// message's band is in the middle of its viewport.
    private func panes() async throws -> (HomeChatRig, HomeLongTextFoldPanesTests.Pane, String) {
        let r = try await HomeChatRig(history: 6, width: Self.size.width, height: Self.size.height)
        let text = HomeLongTextFoldPanesTests.longText(salt: "shot \(UUID().uuidString) ")
        await r.send(text)
        await HomeChatRig.until { [store = r.store] in
            store.transcript(for: HomeChatRig.conversation).contains { $0.plainText == text && $0.messageID != nil }
        }
        for _ in 0..<4 { r.frame() }
        let b = HomeLongTextFoldPanesTests.Pane(r, height: Self.size.height)
        r.window.setFrameOrigin(NSPoint(x: 40, y: 60))
        b.window.setFrameOrigin(NSPoint(x: 60 + Self.size.width, y: 60))
        r.window.orderFrontRegardless()
        b.window.orderFrontRegardless()
        await settle(r, b)
        for demo in [r.view.controller.demo, b.view.controller.demo].compactMap({ $0 }) {
            guard let i = demo.model.rows.firstIndex(where: { Self.shows($0.spec, text) }) else { continue }
            let bandTop = demo.layout.contentTop(i) + Fixture.bubblePadY + CGFloat(LongTextFold.headLines) * Fixture.lineHeight
            demo.setOffset(bandTop - demo.rowsTopInset + MessagesWindowView.cvTop - Self.size.height / 2)
            demo.userScrolled()
        }
        await settle(r, b)
        return (r, b, text)
    }

    private static func shows(_ spec: RowSpec, _ text: String) -> Bool {
        if case let .part(p) = spec.kind, case let .text(t, _) = p.part, t == text, TiledBubble.applies(spec) { true } else { false }
    }

    private func id(_ demo: MessagesWindowView, _ text: String) throws -> ID {
        try #require(demo.model.rows.first { Self.shows($0.spec, text) }.flatMap { row -> ID? in
            if case let .part(p) = row.spec.kind { p.ref.messageId } else { nil }
        })
    }

    private func band(_ demo: MessagesWindowView, _ text: String) throws -> CGPoint {
        for case let cell as RowCell in demo.collection.visibleCells {
            guard let spec = cell.spec, Self.shows(spec, text), let t = cell.tiled, t.folded else { continue }
            let r = cell.convert(t.bandRect, to: demo)
            return CGPoint(x: r.midX, y: r.midY)
        }
        throw HomeLongTextFoldPanesTests.TestError.noBand
    }

    private func settle(_ r: HomeChatRig, _ b: HomeLongTextFoldPanesTests.Pane) async {
        LongTextLayout.measureQueue.waitUntilAllOperationsAreFinished()
        for _ in 0..<8 { await Task.yield(); r.frame(); b.frame() }
        LongTextLayout.measureQueue.waitUntilAllOperationsAreFinished()
        for _ in 0..<4 { await Task.yield(); r.frame(); b.frame() }
    }

    /// Pane A's and pane B's windows side by side, 24 px apart, into `name`.
    private func shoot(_ r: HomeChatRig, _ b: HomeLongTextFoldPanesTests.Pane, _ name: String) throws {
        let a = try #require(HomeLongThreadRootTests.windowServerImage(r.window), "the window server gave no image of pane A")
        let c = try #require(HomeLongThreadRootTests.windowServerImage(b.window), "the window server gave no image of pane B")
        let gap = 24, w = a.width + gap + c.width, h = max(a.height, c.height)
        let ctx = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                         space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        ctx.draw(a, in: CGRect(x: 0, y: h - a.height, width: a.width, height: a.height))
        ctx.draw(c, in: CGRect(x: a.width + gap, y: h - c.height, width: c.width, height: c.height))
        let image = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(Self.out.appendingPathComponent(name) as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
    }
}
