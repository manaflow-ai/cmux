import AppKit
@testable import CmuxHomeCore
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import MessagesLabHome

/// Every bubble contains its own text (Lawrence 2026-12-05 23:53, "new bug we need to fix": his 3-line
/// message with "3 Replies" under it drew a 1-line blue balloon that started in the middle of the first
/// line, the text full width left of it and below it). The real Home view over a real `HomeStore`
/// (`HomeChatRig`): the screenshot's message, the Chief's three thread replies, at widths 320-1600 pt.
/// For each outgoing text row on screen, the cell's fill (its mask: the balloon the person sees) and its
/// text bitmap's glyph pixels must agree: the balloon is the row's body (`RowDraw.bodyRect`), and every
/// glyph pixel lies inside it.
@MainActor @Suite(.serialized) struct HomeBubbleContainsTextTests {
    /// Message 62925, as sent.
    static let text = "restart cmux UI is slightly buggy, it goes to wrong window after restart?? ctrl shift hjkl behavior in this build feels weird\nlowkey hold shift click should just open in split to right, do you have pushback to that?\nmake new mega build with just the stuff i’m certain is ready to be merged, and make new mega build for after that, like pipeline parallelism!!"
    static let widths: [CGFloat] = [320, 434, 520, 628, 760, 900, 1040, 1200, 1400, 1600]

    struct Finding: CustomStringConvertible {
        var width: CGFloat; var key: String; var what: String
        var description: String { "w=\(Int(width)) \(key): \(what)" }
    }

    /// The balloon the cell's fill shows, in cell coordinates (nil: no fill).
    static func fillRect(_ cell: RowCell) -> CGRect? {
        guard !cell.fillContainer.isHidden, let mask = cell.fillContainer.mask else { return nil }
        let f = mask.frame.offsetBy(dx: cell.fillContainer.frame.minX, dy: cell.fillContainer.frame.minY)
        if mask === cell.fillMaskImage {
            // SoftBalloon.mask: 1 pt around the frame and the tail's 6 pt below it.
            return CGRect(x: f.minX + SoftBalloon.pad, y: f.minY + SoftBalloon.pad,
                          width: f.width - 2 * SoftBalloon.pad, height: f.height - 2 * SoftBalloon.pad - SoftBalloon.tailDrop)
        }
        return f
    }

    /// The glyph pixels of the cell's bitmap (an outgoing text row's bitmap is its text only: the fill is a
    /// layer), as a rect in cell coordinates.
    static func glyphRect(_ cell: RowCell) -> CGRect? {
        guard let obj = cell.bitmap.contents, CFGetTypeID(obj as CFTypeRef) == CGImage.typeID else { return nil }
        let img = obj as! CGImage // swiftlint:disable:this force_cast
        let w = img.width, h = img.height
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                               space: CGColorSpaceCreateDeviceRGB(),
                                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return nil }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        // The context's first row in memory is the image's top row.
        for y in 0..<h { for x in 0..<w where px[(y * w + x) * 4 + 3] > 40 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        guard maxX >= 0 else { return nil }
        let f = cell.bitmap.frame
        let sx = f.width / CGFloat(w), sy = f.height / CGFloat(h)
        return CGRect(x: f.minX + CGFloat(minX) * sx, y: f.minY + CGFloat(minY) * sy,
                      width: CGFloat(maxX - minX + 1) * sx, height: CGFloat(maxY - minY + 1) * sy)
    }

    /// Checks every outgoing text row on screen.
    static func check(_ rig: HomeChatRig, width: CGFloat, into findings: inout [Finding], log: inout [String]) {
        check(rig.view, width: width, into: &findings, log: &log)
    }

    static func check(_ view: MessagesLabHomeView, width: CGFloat, into findings: inout [Finding], log: inout [String]) {
        guard let demo = view.controller.demo else { findings.append(Finding(width: width, key: "-", what: "no transcript")); return }
        for case let cell as RowCell in demo.collection.visibleCells where !cell.isHidden {
            guard let spec = cell.spec, case let .part(p) = spec.kind, p.outgoing, case .text = p.part, !TiledBubble.applies(spec) else { continue }
            let body = RowDraw.bodyRect(spec)
            let fill = fillRect(cell)
            let glyphs = glyphRect(cell)
            let fillText: String = fill.map { "\($0)" } ?? "nil"
            let glyphText: String = glyphs.map { "\($0)" } ?? "nil"
            let lineCount: Int = p.text?.lines.count ?? -1
            var line = "w=\(Int(width)) \(spec.key) size=\(p.size) body=\(body)"
            line += " fill=\(fillText) glyphs=\(glyphText) bitmap=\(cell.bitmap.frame)"
            line += " est=\(spec.estimated) lines=\(lineCount) md=\(p.markdown != nil)"
            log.append(line)
            guard let fill else { findings.append(Finding(width: width, key: spec.key, what: "no fill")); continue }
            if abs(fill.minX - body.minX) > 1.5 || abs(fill.maxX - body.maxX) > 1.5 || abs(fill.minY - body.minY) > 1.5 || abs(fill.maxY - body.maxY) > 1.5 {
                findings.append(Finding(width: width, key: spec.key, what: "fill \(fill) is not the body \(body)"))
            }
            if let g = glyphs, !fill.insetBy(dx: -0.5, dy: -0.5).contains(g) {
                findings.append(Finding(width: width, key: spec.key, what: "glyphs \(g) outside fill \(fill)"))
            }
        }
    }

    static func capture(_ rig: HomeChatRig, name: String) { capture(rig.view, name: name) }

    static func capture(_ view: NSView, name: String) {
        guard let layer = view.layer else { return }
        let scale: CGFloat = 2
        let size = view.bounds.size
        guard let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return }
        ctx.scaleBy(x: scale, y: scale)
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        layer.render(in: ctx)
        guard let image = ctx.makeImage() else { return }
        let package = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let out = package.appendingPathComponent(".build/bubble-contains-text/\(name).png")
        try? FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }

    /// Frames with time for the off-main row bitmaps to land.
    static func settle(_ rig: HomeChatRig) async {
        for _ in 0..<8 {
            rig.frame()
            try? await Task.sleep(for: .milliseconds(80))
        }
    }

    /// The Chief answers `root` three times in its thread.
    static func reply3(_ rig: HomeChatRig, root: MessageID, tag: String) async {
        for i in 1...3 {
            let part = CmuxHomeCore.MessagePart.text("Reply \(i): a split to the right. Tab and sidebar rows keep Shift-click for range select.")
            let key = IdempotencyKey("\(tag)_reply_\(i)")
            _ = await rig.post([part], key: key, threadRoot: root)
            rig.frame()
        }
    }

    static func myMessageID(_ rig: HomeChatRig) -> MessageID? {
        rig.store.transcript(for: HomeChatRig.conversation).last(where: { $0.plainText == text })?.messageID
    }

    /// Sent from the field (the send morph), answered in its thread, each width in its own rig.
    @Test func sentMessageWithThreeRepliesAtEachWidth() async throws {
        var findings: [Finding] = [], log: [String] = []
        for w in Self.widths {
            let rig = try await HomeChatRig(history: 4, width: w)
            await rig.send(Self.text)
            await Self.settle(rig)
            Self.check(rig, width: w, into: &findings, log: &log)
            let root = try #require(Self.myMessageID(rig))
            await Self.reply3(rig, root: root, tag: "w\(Int(w))")
            await Self.settle(rig)
            Self.check(rig, width: w, into: &findings, log: &log)
            Self.capture(rig, name: "sent-\(Int(w))")
            rig.stop()
        }
        print(log.joined(separator: "\n"))
        #expect(findings.isEmpty, "\(findings.map(\.description).joined(separator: "\n"))")
    }

    /// One rig, the window resized through every width after the replies (a divider drag, a live resize).
    @Test func resizedThroughEveryWidth() async throws {
        var findings: [Finding] = [], log: [String] = []
        let rig = try await HomeChatRig(history: 4, width: 700)
        defer { rig.stop() }
        await rig.send(Self.text)
        await Self.settle(rig)
        let root = try #require(Self.myMessageID(rig))
        await Self.reply3(rig, root: root, tag: "resize")
        for w in Self.widths + Self.widths.reversed() {
            rig.resize(width: w)
            await Self.settle(rig)
            Self.check(rig, width: w, into: &findings, log: &log)
        }
        Self.capture(rig, name: "resized-end")
        print(log.joined(separator: "\n"))
        #expect(findings.isEmpty, "\(findings.map(\.description).joined(separator: "\n"))")
    }

    /// A second Home pane on the same store (the Chief in Home and in its dock or a floating pane), at another width.
    @MainActor final class SecondPane {
        let window: NSWindow
        let view: MessagesLabHomeView
        init(_ rig: HomeChatRig, width: CGFloat) {
            window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 900), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            view = MessagesLabHomeView(store: rig.store, conversation: HomeChatRig.conversation, me: rig.me, wake: HomeChatRig.NoWake(),
                                       replies: .streaming)
            view.frame = NSRect(x: 0, y: 0, width: width, height: 900)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
        }
        func frame() {
            view.projection.refresh()
            window.contentView?.layoutSubtreeIfNeeded()
            CATransaction.flush()
        }
        func stop() { view.stop(); window.close() }
    }

    /// Two panes of one chat at two widths: I send in one, the Chief answers in the thread; both panes' bubbles hold
    /// their text (the measurement caches are per process, the message's id is one in every pane).
    @Test(arguments: [(CGFloat(933), CGFloat(1150)), (1150, 933), (480, 1150), (1150, 480)])
    func twoPanes(_ widths: (CGFloat, CGFloat)) async throws {
        var findings: [Finding] = [], log: [String] = []
        let rig = try await HomeChatRig(history: 4, width: widths.0)
        let other = SecondPane(rig, width: widths.1)
        func settle() async {
            for _ in 0..<8 {
                rig.frame(); other.frame()
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
        await settle()
        await rig.send(Self.text)
        await settle()
        Self.check(rig, width: widths.0, into: &findings, log: &log)
        Self.check(other.view, width: widths.1, into: &findings, log: &log)
        let root = try #require(Self.myMessageID(rig))
        await Self.reply3(rig, root: root, tag: "two\(Int(widths.0))_\(Int(widths.1))")
        await settle()
        Self.check(rig, width: widths.0, into: &findings, log: &log)
        Self.check(other.view, width: widths.1, into: &findings, log: &log)
        Self.capture(rig, name: "two-\(Int(widths.0))-\(Int(widths.1))-a")
        Self.capture(other.view, name: "two-\(Int(widths.0))-\(Int(widths.1))-b")
        other.stop()
        rig.stop()
        print(log.joined(separator: "\n"))
        #expect(findings.isEmpty, "\(findings.map(\.description).joined(separator: "\n"))")
    }

    /// A long history (rows past the measured window are estimates) at a wide width.
    @Test func longHistory() async throws {
        var findings: [Finding] = [], log: [String] = []
        let rig = try await HomeChatRig(history: 400, width: 1150)
        defer { rig.stop() }
        await rig.send(Self.text)
        await Self.settle(rig)
        let root = try #require(Self.myMessageID(rig))
        await Self.reply3(rig, root: root, tag: "long")
        for w: CGFloat in [1150, 933, 1150, 700, 1150] {
            rig.resize(width: w)
            await Self.settle(rig)
            Self.check(rig, width: w, into: &findings, log: &log)
        }
        Self.capture(rig, name: "long-history")
        print(log.joined(separator: "\n"))
        #expect(findings.isEmpty, "\(findings.map(\.description).joined(separator: "\n"))")
    }

    /// The real view's row spec for message text `text`'s first part.
    static func spec(_ rig: HomeChatRig, where match: (String) -> Bool) -> RowSpec? {
        guard let demo = rig.view.controller.demo else { return nil }
        return demo.model.rows.map(\.spec).last { s in
            guard case let .part(p) = s.kind, case let .text(t, _) = p.part else { return false }
            return match(t)
        }
    }

    /// A cell the recycler hands back to the row it showed (scrolled away and back: the pool is last in, first out)
    /// after it once showed a long text (tiles) and a just-sent 1-line bubble (the crisp shape mask). The reuse put the
    /// crisp mask back with the 1-line row's outline, and the configure of the same row changed nothing: a 1-line
    /// balloon under a 4-line text (Lawrence 2026-12-05 23:53). The long text's own reuse showed no lines.
    @Test func aReusedCellDrawsItsOwnRow() async throws {
        let rig = try await HomeChatRig(history: 4, width: 1150)
        defer { rig.stop() }
        let long = (1...203).map { "\(HomeChatRig.tag) line \($0) Hgjpqy" }.joined(separator: "\n")
        await rig.send("\(HomeChatRig.tag) ok")
        await rig.send(long)
        await rig.send(Self.text)
        await Self.settle(rig)
        let one = try #require(Self.spec(rig) { $0 == "\(HomeChatRig.tag) ok" })
        let tiled = try #require(Self.spec(rig) { $0 == long })
        let mine = try #require(Self.spec(rig) { $0 == Self.text })
        #expect(TiledBubble.applies(tiled))
        let demo = try #require(rig.view.controller.demo)
        let cell = RowCell(frame: CGRect(x: 0, y: 0, width: 1150, height: mine.height + 2 * RowDraw.margin))
        demo.collection.addSubview(cell)
        defer { cell.removeFromSuperview() }
        RowCell.synchronousBitmaps = true
        defer { RowCell.synchronousBitmaps = false }
        var findings: [Finding] = [], log: [String] = []
        // A just-sent 1-line bubble (the crisp shape mask), a long text (tiles), my 3-line message (the soft mask).
        cell.crispEdge = true
        cell.configure(one)
        cell.prepareForReuse()
        cell.crispEdge = false
        cell.configure(tiled)
        cell.prepareForReuse()
        cell.configure(mine)
        // Scrolled away and back: the same cell, the same row.
        cell.prepareForReuse()
        cell.configure(mine)
        func checkCell(_ s: RowSpec) {
            let body = RowDraw.bodyRect(s)
            let fill = Self.fillRect(cell)
            log.append("reuse \(s.key) body=\(body) fill=\(fill.map { "\($0)" } ?? "nil")")
            guard let fill else { findings.append(Finding(width: 1150, key: s.key, what: "no fill")); return }
            if abs(fill.minX - body.minX) > 1.5 || abs(fill.maxX - body.maxX) > 1.5 || abs(fill.minY - body.minY) > 1.5 || abs(fill.maxY - body.maxY) > 1.5 {
                findings.append(Finding(width: 1150, key: s.key, what: "fill \(fill) is not the body \(body)"))
            }
            if let g = Self.glyphRect(cell), !fill.insetBy(dx: -0.5, dy: -0.5).contains(g) {
                findings.append(Finding(width: 1150, key: s.key, what: "glyphs \(g) outside fill \(fill)"))
            }
        }
        checkCell(mine)
        // The long text scrolled away and back: its tiles show again.
        cell.prepareForReuse()
        cell.configure(tiled)
        cell.prepareForReuse()
        cell.configure(tiled)
        if cell.tiled?.isActive != true { findings.append(Finding(width: 1150, key: tiled.key, what: "the reused long text shows no tiles")) }
        print(log.joined(separator: "\n"))
        #expect(findings.isEmpty, "\(findings.map(\.description).joined(separator: "\n"))")
    }

    /// The proof pictures (a fleet step returns `.build/bubble-contains-text/` with `--artifact`): the real view, my message
    /// with three replies, its on-screen cell taken back by the recycler after a just-sent 1-line bubble and a long text
    /// (the sequence of `aReusedCellDrawsItsOwnRow`), at a narrow and a wide pane, dark and light. Run at the head before
    /// the fix and at the fix for the before and after pictures. The test checks only that each was drawn.
    @Test(arguments: [(CGFloat(480), false), (480, true), (1150, false), (1150, true)])
    func reuseShots(_ setup: (CGFloat, Bool)) async throws {
        let (width, light) = setup
        _ = NSApplication.shared
        let saved = Fixture.lightAppearance
        Fixture.lightAppearance = light
        defer { Fixture.lightAppearance = saved }
        let rig = try await HomeChatRig(history: 4, width: width)
        defer { rig.stop() }
        rig.window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        let long = (1...203).map { "\(HomeChatRig.tag) line \($0) Hgjpqy" }.joined(separator: "\n")
        await rig.send("\(HomeChatRig.tag) ok")
        await rig.send(long)
        await rig.send(Self.text)
        await Self.settle(rig)
        // The store names my message once it is committed; the long send before it can still be pending here.
        await HomeChatRig.until { Self.myMessageID(rig) != nil }
        if let root = Self.myMessageID(rig) {
            await Self.reply3(rig, root: root, tag: "shot\(Int(width))\(light)")
            await Self.settle(rig)
        }
        let one = try #require(Self.spec(rig) { $0 == "\(HomeChatRig.tag) ok" })
        let tiled = try #require(Self.spec(rig) { $0 == long })
        let mine = try #require(Self.spec(rig) { $0 == Self.text })
        let demo = try #require(rig.view.controller.demo)
        var shown: RowCell?
        for case let c as RowCell in demo.collection.visibleCells where c.spec?.key == mine.key { shown = c }
        let cell = try #require(shown, "my message is on screen")
        RowCell.synchronousBitmaps = true
        defer { RowCell.synchronousBitmaps = false }
        cell.prepareForReuse()
        cell.crispEdge = true
        cell.configure(one)
        cell.prepareForReuse()
        cell.crispEdge = false
        cell.configure(tiled)
        cell.prepareForReuse()
        cell.configure(mine)
        cell.prepareForReuse()
        cell.configure(mine)
        CATransaction.flush()
        Self.capture(rig, name: "reuse-\(Int(width))-\(light ? "light" : "dark")")
        #expect(Self.fillRect(cell) != nil)
    }

    // MARK: Text and a picture (Lawrence 2026-12-06 01:17, CMUX-2565)

    /// The 01:17 message: a screenshot from the field, then one line of text.
    static let pictureText = "lucas PR for onboarding is merged alr so we should get rid of this version of onboarding"

    /// Sends a picture and the text from the field, as the person does (paste, type, Return).
    static func sendPictureAndText(_ rig: HomeChatRig, dir: URL, hue: CGFloat) async throws {
        let field = try #require(rig.view.controller.demo?.compose.textView.view)
        _ = rig.window.makeFirstResponder(field)
        let url = dir.appendingPathComponent("shot-\(UUID().uuidString).png")
        try ComposerInlineImageShotsTests.png(1412, 1106, hue: hue).write(to: url)
        let prepared = try await rig.store.prepareAttachment(fileURL: url)
        await rig.view.addDraftAttachment(prepared)
        rig.frame()
        field.insertText(pictureText, replacementRange: field.selectedRange())
        rig.frame()
        #expect(rig.view.sendDraft() == nil)
        await rig.view.mediaSettled()
    }

    /// The picture row: its bitmap holds its whole body, and the body keeps the picture's shape (no top cut).
    static func checkPictures(_ view: MessagesLabHomeView, width: CGFloat, into findings: inout [Finding], log: inout [String]) {
        guard let demo = view.controller.demo else { return }
        for case let cell as RowCell in demo.collection.visibleCells where !cell.isHidden {
            guard let spec = cell.spec, case let .part(p) = spec.kind, p.outgoing, case let .attachment(a) = p.part else { continue }
            let body = RowDraw.bodyRect(spec)
            log.append("w=\(Int(width)) \(spec.key) picture body=\(body) bitmap=\(cell.bitmap.frame) cell=\(cell.frame)")
            if !cell.bitmap.frame.insetBy(dx: -0.5, dy: -0.5).contains(body) {
                findings.append(Finding(width: width, key: spec.key, what: "picture body \(body) outside its bitmap \(cell.bitmap.frame)"))
            }
            if let pw = a.width, let ph = a.height, pw > 0, body.height < 359 {
                let want = body.width * CGFloat(ph) / CGFloat(pw)
                if abs(want - body.height) > 2 { findings.append(Finding(width: width, key: spec.key, what: "picture body \(body) is not \(pw)x\(ph)")) }
            }
        }
    }

    /// The rig's view has no wake timer (`HomeChatRig.NoWake`): runs the settles the app's timer runs, past the
    /// landing of the send morphs and their fade.
    static func land(_ rig: HomeChatRig) {
        guard let demo = rig.view.controller.demo else { return }
        demo.settle(at: demo.clock() + 3)
        rig.frame()
        demo.settle(at: demo.clock() + 6)
        rig.frame()
    }

    /// No send morph stays after the bubble lands, and no row's fill reaches into the next row.
    static func checkLanded(_ rig: HomeChatRig, width: CGFloat, into findings: inout [Finding], log: inout [String]) {
        guard let demo = rig.view.controller.demo else { return }
        if !demo.morphs.isEmpty || !demo.fadingMorphs.isEmpty {
            findings.append(Finding(width: width, key: "-", what: "morphs left after landing: \(demo.morphs.keys.sorted()) \(demo.fadingMorphs.keys.sorted())"))
        }
        let cells = demo.collection.visibleCells.compactMap { $0 as? RowCell }.filter { !$0.isHidden && $0.spec != nil }.sorted { $0.frame.minY < $1.frame.minY }
        for (a, b) in zip(cells, cells.dropFirst()) {
            guard let fill = fillRect(a) else { continue }
            let inView = fill.offsetBy(dx: a.frame.minX, dy: a.frame.minY)
            // The fill ends above the next row's body.
            guard let bs = b.spec, case .part = bs.kind else { continue }
            let next = b.frame.minY + RowDraw.bodyRect(bs).minY
            if inView.maxY > next + 1, let ak = a.spec?.key, let bk = b.spec?.key {
                findings.append(Finding(width: width, key: ak, what: "fill \(inView) runs into the next row \(bk) at \(next)"))
            }
        }
    }

    /// Sent from the field at each width: the text bubble holds its text, the picture its shape, no morph stays,
    /// no fill runs into the next row.
    @Test func pictureAndTextFromTheFieldAtEachWidth() async throws {
        var findings: [Finding] = [], log: [String] = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bubble-picture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for w in Self.widths {
            let rig = try await HomeChatRig(history: 4, width: w)
            await rig.send(Self.text)
            try await Self.sendPictureAndText(rig, dir: dir, hue: 0.58)
            _ = await rig.post([CmuxHomeCore.MessagePart.text("Starting an agent to remove the old onboarding now that it is merged.")],
                               key: IdempotencyKey("pic_answer_\(Int(w))"))
            await Self.settle(rig)
            Self.land(rig)
            await Self.settle(rig)
            Self.check(rig, width: w, into: &findings, log: &log)
            Self.checkPictures(rig.view, width: w, into: &findings, log: &log)
            Self.checkLanded(rig, width: w, into: &findings, log: &log)
            Self.capture(rig, name: "picture-\(Int(w))")
            rig.stop()
        }
        print(log.joined(separator: "\n"))
        #expect(findings.isEmpty, "\(findings.map(\.description).joined(separator: "\n"))")
    }

    /// The 01:17 case: the text row of a picture-and-text message, its cell handed back by the recycler after a
    /// just-sent 2-line message (the crisp mask) and a long text (tiles). The reuse put the 2-line message's outline
    /// back, wider and taller than the 1-line text, over the next row (CMUX-2565). At each width.
    @Test func aReusedCellDrawsItsOwnPictureTextRow() async throws {
        var findings: [Finding] = [], log: [String] = []
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bubble-picture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let two = "\(HomeChatRig.tag) It is the driver on that host, not the computer use of cmux: it is not installed there, and it stalled after the first render. Install it, switch to it and finish."
        let long = (1...203).map { "\(HomeChatRig.tag) line \($0) Hgjpqy" }.joined(separator: "\n")
        for w in Self.widths {
            let rig = try await HomeChatRig(history: 4, width: w)
            await rig.send(two)
            await rig.send(long)
            try await Self.sendPictureAndText(rig, dir: dir, hue: 0.33)
            await Self.settle(rig)
            await HomeChatRig.until { Self.spec(rig) { $0 == Self.pictureText } != nil }
            let earlier = try #require(Self.spec(rig) { $0 == two })
            let tiled = try #require(Self.spec(rig) { $0 == long })
            let mine = try #require(Self.spec(rig) { $0 == Self.pictureText })
            let demo = try #require(rig.view.controller.demo)
            let cell = RowCell(frame: CGRect(x: 0, y: 0, width: w, height: max(mine.height, earlier.height) + 2 * RowDraw.margin))
            demo.collection.addSubview(cell)
            RowCell.synchronousBitmaps = true
            cell.crispEdge = true
            cell.configure(earlier)
            cell.prepareForReuse()
            cell.crispEdge = false
            cell.configure(tiled)
            cell.prepareForReuse()
            cell.configure(mine)
            cell.prepareForReuse()
            cell.configure(mine)
            RowCell.synchronousBitmaps = false
            let body = RowDraw.bodyRect(mine)
            let fill = Self.fillRect(cell)
            log.append("w=\(Int(w)) reuse \(mine.key) body=\(body) fill=\(fill.map { "\($0)" } ?? "nil")")
            if let fill {
                if abs(fill.minX - body.minX) > 1.5 || abs(fill.maxX - body.maxX) > 1.5 || abs(fill.minY - body.minY) > 1.5 || abs(fill.maxY - body.maxY) > 1.5 {
                    findings.append(Finding(width: w, key: mine.key, what: "fill \(fill) is not the body \(body)"))
                }
                if let g = Self.glyphRect(cell), !fill.insetBy(dx: -0.5, dy: -0.5).contains(g) {
                    findings.append(Finding(width: w, key: mine.key, what: "glyphs \(g) outside fill \(fill)"))
                }
            } else {
                findings.append(Finding(width: w, key: mine.key, what: "no fill"))
            }
            cell.removeFromSuperview()
            rig.stop()
        }
        print(log.joined(separator: "\n"))
        #expect(findings.isEmpty, "\(findings.map(\.description).joined(separator: "\n"))")
    }
    /// The proof pictures of the 01:17 case: the real view, a 2-line message, a long text and the picture-and-text
    /// message; the text row's on-screen cell taken back by the recycler after the 2-line row and the long text (the
    /// sequence of `aReusedCellDrawsItsOwnPictureTextRow`), at a narrow and a wide pane, dark and light. Written to
    /// `.build/bubble-contains-text/picture-reuse-W-light|dark.png`. The test checks only that each was drawn.
    @Test(arguments: [(CGFloat(480), false), (480, true), (1150, false), (1150, true)])
    func pictureReuseShots(_ setup: (CGFloat, Bool)) async throws {
        let (width, light) = setup
        _ = NSApplication.shared
        let saved = Fixture.lightAppearance
        Fixture.lightAppearance = light
        defer { Fixture.lightAppearance = saved }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("bubble-picture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rig = try await HomeChatRig(history: 4, width: width)
        defer { rig.stop() }
        rig.window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
        let two = "\(HomeChatRig.tag) It is the driver on that host, not the computer use of cmux: it is not installed there, and it stalled after the first render. Install it, switch to it and finish."
        let long = (1...203).map { "\(HomeChatRig.tag) line \($0) Hgjpqy" }.joined(separator: "\n")
        await rig.send(long)
        await rig.send(two)
        try await Self.sendPictureAndText(rig, dir: dir, hue: 0.58)
        _ = await rig.post([CmuxHomeCore.MessagePart.text("Starting an agent to remove the old onboarding now that it is merged.")],
                           key: IdempotencyKey("pic_shot_\(Int(width))\(light)"))
        await Self.settle(rig)
        Self.land(rig)
        await Self.settle(rig)
        await HomeChatRig.until { Self.spec(rig) { $0 == Self.pictureText } != nil }
        let earlier = try #require(Self.spec(rig) { $0 == two })
        let tiled = try #require(Self.spec(rig) { $0 == long })
        let mine = try #require(Self.spec(rig) { $0 == Self.pictureText })
        let demo = try #require(rig.view.controller.demo)
        var shown: RowCell?
        for case let c as RowCell in demo.collection.visibleCells where c.spec?.key == mine.key { shown = c }
        let cell = try #require(shown, "the picture's text is on screen")
        RowCell.synchronousBitmaps = true
        defer { RowCell.synchronousBitmaps = false }
        cell.prepareForReuse()
        cell.crispEdge = true
        cell.configure(earlier)
        cell.prepareForReuse()
        cell.crispEdge = false
        cell.configure(tiled)
        cell.prepareForReuse()
        cell.configure(mine)
        cell.prepareForReuse()
        cell.configure(mine)
        CATransaction.flush()
        Self.capture(rig, name: "picture-reuse-\(Int(width))-\(light ? "light" : "dark")")
        #expect(Self.fillRect(cell) != nil)
    }
}
