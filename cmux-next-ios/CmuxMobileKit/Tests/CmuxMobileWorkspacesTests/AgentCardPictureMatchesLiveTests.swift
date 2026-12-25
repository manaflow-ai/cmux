// The card's picture and its live preview are iOS views: these run in the iOS simulator test pass.
#if os(iOS)
import CmuxMobileDesign
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat
@testable import CmuxMobileWorkspaces

/// An agent tab's grid card draws its preview live, and about a second after the grid rests a
/// picture of it (`AgentCardRasterizer.render`, an `ImageRenderer`) takes its place. On iOS 27.2
/// (2026-12-04, `-cmux-mobile-demo workspaces`) the picture drew the answer's "…" as
/// ImageRenderer's yellow placeholder, and the person's bubble one letter wide down the card's right
/// edge. A picture is drawn with no window, scroll view or UIKit around it, and with none of the
/// app's environment; every row the card shows must still draw in it as it does live.
///
/// Each case lays the preview out live as the grid does (at the page's size in the grid's vertical
/// scroll view, in the app's tint, `ShellTabs`), draws its layers, draws the card's picture at the
/// same size and scale, and compares the two row by row (each row's frame from the live layout).
@MainActor @Suite(.serialized) struct AgentCardPictureMatchesLiveTests {
    final class Source: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "claude", agentName: "Claude", cwd: "~", workspaceTitle: "w", macName: "m")
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    static let page = CGSize(width: 402, height: 874)
    static let topInset: CGFloat = 70
    static let bottomInset: CGFloat = 110
    static let at = Date(timeIntervalSince1970: 1_000_000)

    /// A prompt long enough to wrap at the bubble's cap (80% of the column).
    static let longPrompt = "Refactor the transport layer so the dialer picks WebRTC or the built-in link at runtime, "
        + "and keep the frame format exactly as it is today so older Macs still pair."

    enum Case: String, CaseIterable, Sendable, CustomTestStringConvertible {
        /// The demo's card (cards.png): a short and a long prompt, answers and their action rows.
        case promptsAndAnswers
        /// An answer's Markdown: a list, a code card, a table and a quote.
        case markdown
        /// A finished turn's tool calls: its Worked line and the edited-files card (the demo's
        /// `transport-report.html`, whose folder only just fits beside its counts).
        case tools
        /// A running turn's tool calls: a read and a command (their group row), and an edit on its
        /// own with its diff (scrolled sideways), the turn still working.
        case running
        /// Another agent's message (its card) and a Chief's (its blue bubble).
        case incoming
        /// A failed turn: its card, with Retry with another model beside Retry.
        case failed
        /// The demo's waiting question.
        case question
        /// Code lines wrapped (Settings → Terminal → Wrap code and diff lines): an answer's code
        /// card and table.
        case wrappedCode
        /// Diff lines wrapped: a running turn's edit.
        case wrappedDiff

        var testDescription: String { rawValue }

        /// The row kinds the case is for: the card must show each.
        var kinds: Set<String> {
            switch self {
            case .promptsAndAnswers: ["prompt", "block", "actions"]
            case .markdown: ["block", "actions"]
            case .tools: ["worked", "editedFiles", "actions"]
            case .running: ["toolGroup", "edit", "working"]
            case .incoming: ["incoming", "actions"]
            case .failed: ["failed"]
            case .question: ["question"]
            case .wrappedCode: ["block", "actions"]
            case .wrappedDiff: ["edit", "working"]
            }
        }
    }

    static func prompt(_ text: String, _ id: String, at offset: Double) -> [AgentSessionEvent] {
        [.userMessage(text: text, promptId: "p-\(id)", turnId: id, attachments: [], at: at.addingTimeInterval(offset)),
         .turnStarted(turnId: id, at: at.addingTimeInterval(offset))]
    }

    static func answer(_ text: String, _ id: String, at offset: Double, status: AgentTurn.Status = .completed,
                       error: String? = nil) -> [AgentSessionEvent] {
        [.update(.agentMessageChunk(text: text, messageId: "m-\(id)")),
         .turnResult(turnId: id, status: status, errorText: error, at: at.addingTimeInterval(offset + 41))]
    }

    static let markdown = """
    Every link frame is a fixed 9-byte header followed by the payload:

    - **len**: the payload's length, big endian.
    - **channel**: odd for the phone, even for the Mac.

    ```rust
    pub struct Frame {
        len: u32,
        channel: u32,
        kind: FrameKind,
        payload: Bytes,
    }
    ```

    | Type | Meaning |
    | --- | --- |
    | `0` open | open a channel |
    | `1` data | raw bytes |

    > The transport underneath never sees channels.
    """

    static let editOld = (0 ..< 12).map { "    let value\($0) = dial(config, attempt: \($0))" }.joined(separator: "\n")
    static let editNew = (0 ..< 12).map { $0 % 4 == 0 ? "    let value\($0) = try await LinkDialer.shared.dial(config, attempt: \($0), transport: .webrtc)" : "    let value\($0) = dial(config, attempt: \($0))" }
        .joined(separator: "\n")

    static func events(_ scenario: Case) -> [AgentSessionEvent] {
        switch scenario {
        case .promptsAndAnswers:
            return prompt(longPrompt, "t1", at: 0) + answer("The dialer now takes the transport from Settings; the frame layer is unchanged.", "t1", at: 0)
                + prompt("Refactor transport layer", "t2", at: 60) + answer("Both test suites pass. Two product decisions before I wire Settings.", "t2", at: 60)
        case .markdown, .wrappedCode:
            return prompt("What does the link framing look like today?", "t1", at: 0) + answer(markdown, "t1", at: 0)
        case .tools, .running, .wrappedDiff:
            return toolEvents(running: scenario != .tools)
        case .incoming:
            let lane = AgentIncoming(messages: [.init(sender: "lane-ios", text: "The simulator build is green; the device build waits for a runner.", senderID: "acp:lane")],
                                     harness: "codex", raw: "The simulator build is green; the device build waits for a runner.")
            let chief = AgentIncoming(messages: [.init(sender: "Leo's Chief", text: "Land the transport switch once both builds pass, and tell me when it is out.")],
                                      raw: "Land the transport switch once both builds pass, and tell me when it is out.", chief: "agent_chief")
            return prompt(lane.raw, "t1", at: 0) + [.promptFrom(turnId: "t1", incoming: lane)] + answer("Noted: I'll wait for the device build.", "t1", at: 0)
                + prompt(chief.raw, "t2", at: 60) + [.promptFrom(turnId: "t2", incoming: chief)] + answer("I'll land it once both builds pass.", "t2", at: 60)
        case .failed:
            return [.modelsAvailable([ACPModelInfo(id: "opus", name: "Opus"), ACPModelInfo(id: "sonnet", name: "Sonnet")], current: "opus")]
                + prompt("Refactor transport layer", "t1", at: 0)
                + [.turnResult(turnId: "t1", status: .failed, errorText: "The model is overloaded. Try again in a moment.", at: at.addingTimeInterval(41))]
        case .question:
            return prompt("Refactor transport layer", "t1", at: 0)
                + [.update(.agentMessageChunk(text: MockScript.beforeQuestion, messageId: "m-t1")), .question(MockScript.question(session: "s"))]
        }
    }

    /// A read and a command, a line of the answer, and an edit: an edit on its own draws its diff
    /// (`DiffSnippet`), one beside other calls folds into their group's row.
    static func toolEvents(running: Bool) -> [AgentSessionEvent] {
        prompt("Refactor transport layer", "t9", at: 120) + [
            .update(.toolCall(ACPToolCall(id: "read", title: "Read LinkDialer.swift", kind: .read, status: .completed,
                                          content: [.content(.text("public struct LinkDialer: Sendable {}"))],
                                          locations: [.init(path: "CmuxMobileTransport/LinkDialer.swift")]))),
            .update(.toolCall(ACPToolCall(id: "run", title: "swift test --filter Link", kind: .execute, status: .completed,
                                          content: [.content(.text("Test Suite 'LinkTests' passed.\n     Executed 14 tests, with 0 failures"))],
                                          rawInput: .object(["command": .string("swift test --filter Link")])))),
            .update(.agentMessageChunk(text: "The tests pass. Switching the dialer to the transport from Settings.", messageId: "m-t9-plan")),
            .update(.toolCall(ACPToolCall(id: "edit", title: "Edit LinkDialer.swift", kind: .edit, status: .completed,
                                          content: [.diff(path: "CmuxMobileTransport/LinkDialer.swift", oldText: editOld, newText: editNew)]))),
        ] + (running ? [] : [
            .update(.toolCall(ACPToolCall(id: "report", title: "Write transport-report.html", kind: .edit, status: .completed,
                                          content: [.diff(path: "cmux-next-ios/verify/transport-report.html", oldText: nil, newText: report)]))),
        ] + answer("The dialer takes the transport now. Both test suites pass.", "t9", at: 120))
    }

    /// A new 29-line file, as the demo's report.
    static let report = (0 ..< 29).map { "<p>Relay round trip \($0): \(40 + $0) ms</p>" }.joined(separator: "\n")

    /// The card as the grid draws it live: the preview at the page's size in the grid's vertical
    /// scroll view (`TabOverview`), in the app's tint (`ShellTabs`).
    struct LiveCard: View {
        let store: AgentChatStore
        let turns: [AgentTurn]
        let colorScheme: ColorScheme
        let origin: (CGPoint) -> Void

        var body: some View {
            ScrollView(.vertical) {
                AgentChatPreview(store: store, turns: turns, topInset: AgentCardPictureMatchesLiveTests.topInset,
                                 bottomInset: AgentCardPictureMatchesLiveTests.bottomInset)
                    .frame(width: AgentCardPictureMatchesLiveTests.page.width, height: AgentCardPictureMatchesLiveTests.page.height, alignment: .top)
                    .onGeometryChange(for: CGPoint.self, of: { $0.frame(in: .global).origin }) { origin($0) }
            }
            .scrollIndicators(.hidden)
            .ignoresSafeArea()
            .tint(CmuxMobileTheme.standard.colors.label.color)
            .environment(\.colorScheme, colorScheme)
        }
    }

    /// RGBA bytes of `image`, at its pixel size.
    struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(_ image: UIImage) throws {
            let cg = try #require(image.cgImage)
            width = cg.width
            height = cg.height
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                              bytesPerRow: cg.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                return true
            }
            try #require(drawn)
            self.bytes = bytes
        }

        func pixel(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (y * width + x) * 4
            return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
        }
    }

    struct RowDiff {
        var id: String
        var kind: String
        /// The row's slot on the card: from its top to the next row's, the card's width.
        var frame: CGRect
        /// Pixels that differ (`compare`), over the slot's pixels.
        var changed: Int
        var total: Int
        /// ImageRenderer's placeholder (yellow) pixels in the picture that the live card has not.
        var placeholder: Int
        var fraction: Double { total == 0 ? 0 : Double(changed) / Double(total) }
    }

    /// Each row's slot compared pixel by pixel. A pixel differs when its colors are more than 48
    /// apart in a channel and neither side's color is within a pixel of it on the other (text's
    /// antialiasing lands a pixel apart between a layer's drawing and `ImageRenderer`'s): a
    /// missing or squeezed bubble, an undrawn code card, a placeholder or another tint all differ.
    static func compare(live: Pixels, picture: Pixels, rows: [(id: String, kind: String, frame: CGRect)], scale: CGFloat) -> [RowDiff] {
        func yellow(_ p: (Int, Int, Int)) -> Bool { p.0 > 200 && p.1 > 150 && p.2 < 70 && p.0 - p.1 > 15 }
        func close(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Bool { max(abs(a.0 - b.0), abs(a.1 - b.1), abs(a.2 - b.2)) <= 48 }
        func near(_ p: (Int, Int, Int), _ image: Pixels, _ x: Int, _ y: Int) -> Bool {
            for ny in max(0, y - 1) ... min(image.height - 1, y + 1) {
                for nx in max(0, x - 1) ... min(image.width - 1, x + 1) where close(p, image.pixel(nx, ny)) { return true }
            }
            return false
        }
        let sorted = rows.sorted { $0.frame.minY < $1.frame.minY }
        return sorted.enumerated().map { index, row in
            let bottom = index + 1 < sorted.count ? sorted[index + 1].frame.minY : row.frame.maxY
            let slot = CGRect(x: 0, y: row.frame.minY, width: page.width, height: max(0, bottom - row.frame.minY))
            let rect = slot.intersection(CGRect(origin: .zero, size: page))
            guard !rect.isNull, rect.width > 1, rect.height > 1 else { return RowDiff(id: row.id, kind: row.kind, frame: slot, changed: 0, total: 0, placeholder: 0) }
            let x0 = Int((rect.minX * scale).rounded(.up)), x1 = min(live.width, picture.width, Int((rect.maxX * scale).rounded(.down)))
            let y0 = Int((rect.minY * scale).rounded(.up)), y1 = min(live.height, picture.height, Int((rect.maxY * scale).rounded(.down)))
            var changed = 0, total = 0, placeholder = 0
            for y in y0 ..< max(y0, y1) {
                for x in x0 ..< max(x0, x1) {
                    let a = live.pixel(x, y), b = picture.pixel(x, y)
                    total += 1
                    if !close(a, b), !near(a, picture, x, y) || !near(b, live, x, y) { changed += 1 }
                    if yellow(b), !yellow(a) { placeholder += 1 }
                }
            }
            return RowDiff(id: row.id, kind: row.kind, frame: slot, changed: changed, total: total, placeholder: placeholder)
        }
    }

    /// Rows that move on their own (the working row's spinner and clock): drawn without the
    /// placeholder, at rest where the live row moves.
    static func moves(_ kind: String) -> Bool { kind == "working" }

    static func kind(_ row: ChatRow) -> String {
        String(describing: row.kind).prefix { $0 != "(" }.description
    }

    /// Math is drawn by a web view (`WebMarkdownView`), which a picture cannot draw: a card that
    /// shows math stays live, and the rasterizer does not try its turns again.
    @Test func aCardShowingMathStaysLive() async throws {
        let store = AgentChatStore(source: Source())
        store.nextFrame = nil
        store.apply(.batch(Self.prompt("How long is a frame?", "t1", at: 0)
            + Self.answer("A frame is its header and its payload:\n\n$$n = 9 + len$$\n\nThe header is fixed.", "t1", at: 0)))
        let feed = AgentCardFeed(store: store)
        let key = AgentCardRasterKey.current(feed, turns: store.turns, colorScheme: .light, page: Self.page, visibleHeight: Self.page.height,
                                             topInset: Self.topInset, bottomInset: Self.bottomInset, scale: 1)
        try #require(key.isDrawable)
        #expect(!AgentChatPreview.drawsAsStill(store: store, turns: store.turns))
        let rasterizer = AgentCardRasterizer()
        rasterizer.want(feed, key)
        rasterizer.setIdle(true)
        defer { rasterizer.setIdle(false) }
        rasterizer.frame()
        #expect(feed.raster == nil, "no picture: the card draws its math live")
        #expect(rasterizer.isDone(feed, key), "and is not drawn again for the same turns")
        #expect(rasterizer.renders == 0)

        // The same chat without math is drawn.
        let plain = AgentChatStore(source: Source())
        plain.nextFrame = nil
        plain.apply(.batch(Self.prompt("How long is a frame?", "t1", at: 0) + Self.answer("Nine bytes and its payload.", "t1", at: 0)))
        #expect(AgentChatPreview.drawsAsStill(store: plain, turns: plain.turns))
    }

    @Test(arguments: Case.allCases, [ColorScheme.light, .dark])
    func everyRowOfTheCardsPictureDrawsAsItDoesLive(_ scenario: Case, _ colorScheme: ColorScheme) async throws {
        // The setting is the process's (UserDefaults.standard): other suites' views observe it
        // (`@AppStorage` in a code card and a tool row), so it is written only for the cases that
        // need it changed, and put back only then.
        let defaults = UserDefaults.standard
        let wrap = scenario == .wrappedCode || scenario == .wrappedDiff
        let wrapBefore = defaults.object(forKey: CmuxMobilePreferences.Key.wrapCode)
        let changesWrap = CmuxMobilePreferences.wrapCode(defaults) != wrap
        if changesWrap { defaults.set(wrap, forKey: CmuxMobilePreferences.Key.wrapCode) }
        defer { if changesWrap { defaults.set(wrapBefore, forKey: CmuxMobilePreferences.Key.wrapCode) } }

        let store = AgentChatStore(source: Source())
        store.nextFrame = nil
        store.apply(.batch(Self.events(scenario)))
        let turns = store.turns
        try #require(!turns.isEmpty)
        let feed = AgentCardFeed(store: store)

        // Live: the card in a window the page's size, as the grid lays it out.
        let window = UIWindow(frame: CGRect(origin: .zero, size: Self.page))
        window.overrideUserInterfaceStyle = colorScheme == .dark ? .dark : .light
        var origin = CGPoint.zero
        var frames: [String: CGRect] = [:]
        // Only this case's chat: suites beside this one lay out previews with the same row ids.
        let chat = ObjectIdentifier(store)
        PreviewRowProbe.report = { from, id, frame in if from == chat { frames[id] = frame } }
        defer { PreviewRowProbe.report = nil }
        let host = UIHostingController(rootView: LiveCard(store: store, turns: turns, colorScheme: colorScheme) { origin = $0 })
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        // The rows' diffs are computed off the main thread when an edit row first draws: both sides
        // are drawn once they land.
        let diffsBefore = store.diffs.version
        for _ in 0 ..< 20 {
            try await Task.sleep(for: .milliseconds(16)) // test: one display frame of layout
            host.view.layoutIfNeeded()
        }
        if scenario == .tools || scenario == .running || scenario == .wrappedDiff {
            for _ in 0 ..< 300 where store.diffs.version == diffsBefore { try await Task.sleep(for: .milliseconds(10)) }
            // Until every edit's diff has landed: the version holds for 20 frames.
            var settled = 0, version = store.diffs.version
            for _ in 0 ..< 200 where settled < 20 {
                try await Task.sleep(for: .milliseconds(16)) // test: one display frame of layout
                host.view.layoutIfNeeded()
                settled = store.diffs.version == version ? settled + 1 : 0
                version = store.diffs.version
            }
        }
        // The rows' frames in the live layout; the picture's own layout reports through the probe too.
        let liveFrames = frames
        PreviewRowProbe.report = nil
        let shown = AgentChatPreviewModel().tail(of: store, turns: turns)
        let rows = shown.compactMap { row -> (id: String, kind: String, frame: CGRect)? in
            guard let frame = liveFrames[row.id] else { return nil }
            return (row.id, Self.kind(row), frame.offsetBy(dx: -origin.x, dy: -origin.y))
        }
        try #require(!rows.isEmpty, "the live card laid out its rows")

        // At the screen's resolution, and at a grid card's (`WorkspaceTabsSource.cardScale`, two
        // columns): the card's picture is drawn at the card's, its page laid out at the screen's.
        // Each picture lays every row out where the live card does (to 0.01 pt) and draws no
        // placeholder. At the screen's resolution it also draws each row's pixels as the live card
        // does; at the card's, text is rasterized differently (the live card's 3x text minified,
        // the picture's drawn at 1.3x, as on screen), so its pixels are compared by layout only.
        let screen = window.traitCollection.displayScale > 0 ? window.traitCollection.displayScale : 3
        let card = screen * ((Self.page.width - 48) / 2).rounded(.down) / Self.page.width
        let name = "\(scenario.rawValue)-\(colorScheme == .dark ? "dark" : "light")"
        for (resolution, scale) in [("screen", screen), ("card", card)] {
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = true
            let liveImage = UIGraphicsImageRenderer(bounds: CGRect(origin: .zero, size: Self.page), format: format).image { context in
                window.traitCollection.performAsCurrent { host.view.layer.render(in: context.cgContext) }
            }
            let key = AgentCardRasterKey.current(feed, turns: turns, colorScheme: colorScheme, page: Self.page, visibleHeight: Self.page.height,
                                                 topInset: Self.topInset, bottomInset: Self.bottomInset, scale: scale, layoutScale: screen)
            try #require(key.isDrawable)
            var pictureFrames: [String: CGRect] = [:]
            PreviewRowProbe.report = { from, id, frame in if from == chat { pictureFrames[id] = frame } }
            let drawn = AgentCardRasterizer.render(feed, key)
            PreviewRowProbe.report = nil
            let picture = try #require(drawn)
            // Whole pixels: at a card's scale the page's height rounds up by under a pixel.
            try #require(picture.size.width == Self.page.width && abs(picture.size.height - Self.page.height) * scale < 1, "picture \(picture.size)")

            let label = resolution == "screen" ? name : "\(name)-card"
            for row in rows {
                guard let laid = pictureFrames[row.id] else {
                    Issue.record("\(label): the picture laid out no \(row.kind) \(row.id)")
                    continue
                }
                let off = max(abs(laid.minX - row.frame.minX), abs(laid.minY - row.frame.minY),
                              abs(laid.width - row.frame.width), abs(laid.height - row.frame.height))
                #expect(off < 0.01, "\(label): the picture lays \(row.kind) \(row.id) out at \(laid), the live card at \(row.frame)")
            }
            if let png = liveImage.pngData() { Attachment.record(png, named: "\(label)-live.png") }
            if let png = picture.pngData() { Attachment.record(png, named: "\(label)-picture.png") }

            let diffs = Self.compare(live: try Pixels(liveImage), picture: try Pixels(picture), rows: rows, scale: scale)
            let report = diffs.map { String(format: "%@ %@ y=%.0f h=%.0f changed=%.4f (%d of %d px) placeholder=%d", $0.kind, $0.id, $0.frame.minY, $0.frame.height,
                                            $0.fraction, $0.changed, $0.total, $0.placeholder) }
            print("CARDPICTURE \(label) origin=\(origin) scale=\(scale)\n  " + report.joined(separator: "\n  "))
            Attachment.record(report.joined(separator: "\n"), named: "\(label)-rows.txt")
            // Rows above the card's top are not on it.
            let missing = scenario.kinds.subtracting(diffs.filter { $0.total > 0 }.map(\.kind))
            #expect(missing.isEmpty, "\(label): the card shows no \(missing.sorted()) row")
            for diff in diffs {
                #expect(diff.placeholder == 0, "\(label): the picture draws ImageRenderer's placeholder in \(diff.kind) \(diff.id): \(diff.placeholder) px")
                if Self.moves(diff.kind) || resolution == "card" { continue }
                #expect(diff.fraction <= 0.002, "\(label): \(diff.kind) \(diff.id) draws differently in the picture: \(diff.changed) of \(diff.total) px")
            }
        }
    }
}
#endif
