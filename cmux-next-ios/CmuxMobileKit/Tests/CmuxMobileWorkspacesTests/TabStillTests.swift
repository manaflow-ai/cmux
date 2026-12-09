// TabsKitStill is iOS-only: these run in the iOS simulator test pass.
#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import CmuxTabsKit
import Foundation
import Observation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-04: the dock's stills and the tab grid's card pictures showed a chat's More button as
/// a yellow square with a red prohibited sign, the prompt's bubble as a tall gray bar down the right
/// edge and the share glyph in blue. SwiftUI's `ImageRenderer` drew them; a still is now drawn by
/// `TabsKitStill`, which hosts the card as a page is and draws its layers.
@MainActor @Suite(.serialized) struct TabStillTests {
    final class Silent: AgentSessionSource {
        let summary = AgentSessionSummary(id: "s", name: "S", harness: "codex", agentName: "Codex", cwd: "~", workspaceTitle: "w", macName: "m")
        func events() -> AsyncStream<AgentSessionEvent> { AsyncStream { _ in } }
        func send(_ intent: AgentClientIntent) {}
    }

    /// An image's pixels, RGBA, premultiplied (opaque stills: straight).
    struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        init(_ image: UIImage) throws {
            let cg = try #require(image.cgImage)
            width = cg.width
            height = cg.height
            var bytes = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
            let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                              bytesPerRow: cg.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                return true
            }
            try #require(drawn)
            self.bytes = bytes
        }

        func count(_ match: (Int, Int, Int) -> Bool) -> Int {
            var n = 0
            for p in 0 ..< width * height where match(Int(bytes[p * 4]), Int(bytes[p * 4 + 1]), Int(bytes[p * 4 + 2])) { n += 1 }
            return n
        }

        /// The placeholder `ImageRenderer` draws for a view UIKit draws: a yellow square (255, 204, 0).
        var placeholderYellow: Int { count { r, g, b in r > 230 && (180 ... 225).contains(g) && b < 60 } }
        /// The system blue's glyphs (light 0,136,255; dark 0,145,255; dimmed on a dark page): blue well over red and green.
        var blue: Int { count { r, g, b in b > 60 && b - r > 50 && b - g > 25 } }

        /// Pixels more than a few levels from the first (the page's ground): what is drawn on it.
        var drawn: Int {
            let r0 = Int(bytes[0]), g0 = Int(bytes[1]), b0 = Int(bytes[2])
            return count { r, g, b in abs(r - r0) > 24 || abs(g - g0) > 24 || abs(b - b0) > 24 }
        }

        /// The columns and rows `match` fills (its bounding box), or nil.
        /// Pixels whose colour differs from `other`'s by more than a few levels (same size).
        func differing(_ other: Pixels) -> Int {
            guard width == other.width, height == other.height else { return width * height }
            var n = 0
            for i in stride(from: 0, to: bytes.count, by: 4)
            where abs(Int(bytes[i]) - Int(other.bytes[i])) > 8 || abs(Int(bytes[i + 1]) - Int(other.bytes[i + 1])) > 8
                || abs(Int(bytes[i + 2]) - Int(other.bytes[i + 2])) > 8 { n += 1 }
            return n
        }

        func box(_ match: (Int, Int, Int) -> Bool) -> (width: Int, height: Int)? {
            var minX = width, minY = height, maxX = -1, maxY = -1
            for y in 0 ..< height {
                for x in 0 ..< width {
                    let p = (y * width + x) * 4
                    guard match(Int(bytes[p]), Int(bytes[p + 1]), Int(bytes[p + 2])) else { continue }
                    minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                }
            }
            return maxX < 0 ? nil : (maxX - minX + 1, maxY - minY + 1)
        }
    }

    static let page = CGSize(width: 402, height: 874)

    /// A chat of one finished turn: the prompt's bubble, the answer and its action row (copy,
    /// share, More), as the bug's screenshot shows it.
    static func answeredChat() -> AgentChatStore {
        let store = AgentChatStore(source: Silent())
        store.nextFrame = nil
        answer(store)
        return store
    }

    /// The turn `answeredChat()` holds, arriving in `store`.
    static func answer(_ store: AgentChatStore) {
        let at = Date(timeIntervalSince1970: 1_000_000)
        store.apply(.batch([
            .userMessage(text: "Say hi", promptId: "p1", turnId: "t1", attachments: [], at: at),
            .turnStarted(turnId: "t1", at: at),
            .update(.agentMessageChunk(text: "Hi! What would you like to work on today?", messageId: "m1")),
            .turnResult(turnId: "t1", status: .completed, errorText: nil, at: at.addingTimeInterval(3)),
        ]))
    }

    /// A `Menu` (its button is UIKit's) drawn into a still: no placeholder. `ImageRenderer` drew it
    /// as a yellow square with a red prohibited sign.
    @Test(arguments: ["light", "dark"])
    func aMenuIsDrawnNotItsPlaceholder(_ appearance: String) throws {
        let style: UIUserInterfaceStyle = appearance == "dark" ? .dark : .light
        let view = HStack {
            Menu { Button("Copy") {} } label: { Image(systemName: "ellipsis").font(.system(size: 40)).frame(width: 80, height: 80) }
            Spacer()
        }
        .padding(20)
        .background(Color(uiColor: .systemBackground))
        let image = try #require(TabsKitStill.image(view, layout: CGSize(width: 200, height: 120), scale: 2, style: style))
        let pixels = try Pixels(image)
        #expect(pixels.placeholderYellow == 0, "no placeholder: \(pixels.placeholderYellow) yellow pixels")
        // The glyph itself is there: pixels that are not the page's ground.
        let ground = style == .dark ? 0 : 255
        #expect(pixels.count { r, g, b in abs(r - ground) > 60 || abs(g - ground) > 60 || abs(b - ground) > 60 } > 100)
    }

    /// A bubble sized by `containerRelativeFrame` (the chat's prompt bubble): as wide as its text, one
    /// line tall. `ImageRenderer` found no container, gave it no width and stacked its letters down
    /// the card's right edge, a tall gray bar like a scroll knob.
    @Test func aContainerRelativeFrameMeasuresThePage() throws {
        let view = VStack {
            Text("Say hi")
                .font(.system(size: 17))
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color(red: 1, green: 0, blue: 0), in: .rect(cornerRadius: 18))
                .containerRelativeFrame(.horizontal, alignment: .trailing) { width, _ in min(width * 0.8, 560) }
            Spacer()
        }
        .padding(.top, 40)
        .background(Color.white)
        let image = try #require(TabsKitStill.image(view, layout: Self.page, scale: 1, style: .light))
        let bubble = try #require(try Pixels(image).box { r, g, b in r > 200 && g < 60 && b < 60 }, "the bubble is drawn")
        #expect(bubble.width > 50, "the bubble is as wide as its text: \(bubble)")
        #expect(bubble.height < 80, "one line tall, not a bar down the edge: \(bubble)")
        #expect(bubble.width > bubble.height, "wider than tall: \(bubble)")
    }

    /// A horizontal `ScrollView` (a chat's markdown table) is drawn; `ImageRenderer` drew it empty.
    @Test func aHorizontalScrollViewIsDrawn() throws {
        let view = ScrollView(.horizontal) {
            Color(red: 1, green: 0, blue: 0).frame(width: 600, height: 60)
        }
        .frame(height: 60)
        .background(Color.white)
        let image = try #require(TabsKitStill.image(view, layout: CGSize(width: 300, height: 100), scale: 1, style: .light))
        let red = try Pixels(image).count { r, g, b in r > 200 && g < 60 && b < 60 }
        #expect(red > 300 * 50, "the table's row is drawn: \(red) red pixels")
    }

    /// An agent tab's grid card picture (`AgentCardRasterizer.render`) of a finished turn, light and
    /// dark: no placeholder where the More button is and no blue share glyph (the app's tint, as the
    /// page draws it).
    @Test(arguments: ["light", "dark"])
    func anAgentCardPictureDrawsItsActionRowAsThePage(_ appearance: String) throws {
        let scheme: ColorScheme = appearance == "dark" ? .dark : .light
        let feed = AgentCardFeed(store: Self.answeredChat())
        try #require(feed.turns.count == 1)
        let key = AgentCardRasterKey.current(feed, colorScheme: scheme, page: Self.page, visibleHeight: Self.page.height,
                                             topInset: 70, bottomInset: 110, scale: 2)
        try #require(key.isDrawable)
        let image = try #require(AgentCardRasterizer.render(feed, key))
        let pixels = try Pixels(image)
        #expect(pixels.placeholderYellow == 0, "\(appearance): no placeholder: \(pixels.placeholderYellow) yellow pixels")
        #expect(pixels.blue < 20, "\(appearance): no blue glyph: \(pixels.blue) blue pixels")
        #expect(pixels.drawn > 2000, "\(appearance): the chat is drawn: \(pixels.drawn) pixels")
    }

    /// A still is out of date when what its content read changes: its watch hears a read in a
    /// view's body and one inside a `GeometryReader` (a terminal card's), and nothing while it
    /// lays the content out again (`arm`).
    @Test func aStillsWatchHearsWhatItsContentRead() async throws {
        let box = ObservedBox()
        let heard = HeardCount()
        let watch = TabsKitStillWatch(BoxReader(box: box), layout: CGSize(width: 120, height: 80)) { heard.count += 1 }
        for (n, change) in ([{ box.title = "c" }, { box.inner = "d" }] as [@MainActor () -> Void]).enumerated() {
            watch.arm()
            try await Task.sleep(for: .milliseconds(50))
            #expect(heard.count == n, "arming is not a change")
            change()
            for _ in 0 ..< 100 where heard.count == n { try await Task.sleep(for: .milliseconds(10)) }
            #expect(heard.count == n + 1, "the watch hears change \(n)")
        }
    }

    /// An agent card drawn into a still asks for no picture: its key (at the still's size and
    /// density) would become the rasterizer's template for the grid's cards.
    @Test func anAgentCardInAStillAsksForNoPicture() async throws {
        let feed = AgentCardFeed(store: Self.answeredChat())
        let rasterizer = AgentCardRasterizer()
        let card = AgentTabCard(feed: feed, rasterizer: rasterizer, cardScale: 0.44, page: Self.page, topInset: 70, bottomInset: 110)
        let image = try #require(TabsKitStill.image(card, layout: Self.page, output: CGSize(width: 190, height: 413), scale: 2, style: .dark))
        let drawn = try Pixels(image).drawn
        #expect(drawn > 500, "the chat is drawn: \(drawn) pixels")
        try await Task.sleep(for: .milliseconds(50))
        #expect(rasterizer.lastKey == nil, "no picture asked for")
    }

    /// A chat's still is the chat as it is now, not the grid card's copy of its turns (that copy
    /// catches up only while the grid rests). The dock showed a chat that filled in after its card
    /// was made (the mock's working chat, Greeting Message) as its empty state, and the still's
    /// watch heard nothing to draw it again.
    @Test func anAgentCardsStillIsItsChatAsItIsNow() async throws {
        let rasterizer = AgentCardRasterizer()
        func card(_ feed: AgentCardFeed) -> AgentTabCard {
            AgentTabCard(feed: feed, rasterizer: rasterizer, cardScale: 0.44, page: Self.page, topInset: 70, bottomInset: 110)
        }
        let store = AgentChatStore(source: Silent())
        store.nextFrame = nil
        let feed = AgentCardFeed(store: store)
        let heard = HeardCount()
        let watch = TabsKitStillWatch(card(feed), layout: Self.page) { heard.count += 1 }
        watch.arm()
        Self.answer(store)
        for _ in 0 ..< 100 where heard.count == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(heard.count > 0, "the still's watch hears its chat change")
        #expect(feed.turns.isEmpty, "the grid card's copy waits for the grid to rest")
        let still = try Pixels(#require(TabsKitStill.image(card(feed), layout: Self.page, scale: 1, style: .dark)))
        let answered = try Pixels(#require(TabsKitStill.image(card(AgentCardFeed(store: Self.answeredChat())),
                                                               layout: Self.page, scale: 1, style: .dark)))
        let differing = still.differing(answered)
        #expect(differing < still.width * still.height / 200, "the still shows the answered chat: \(differing) pixels differ")
    }
}

@Observable @MainActor private final class ObservedBox {
    var title = "a"
    var inner = "b"
}

@MainActor private final class HeardCount {
    var count = 0
}

private struct BoxReader: View {
    let box: ObservedBox
    var body: some View {
        VStack {
            Text(box.title)
            GeometryReader { _ in Text(box.inner) }
        }
    }
}
#endif
