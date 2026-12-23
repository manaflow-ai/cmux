import AppKit
import CmuxMetalTranscript
import CmuxMetalTranscriptCore
@testable import CmuxNextAgentPane
import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// A preview in a reply is the page's own card while the transcript rests, and a picture of it while that moves. Metal drew its source.
@MainActor @Suite("Metal transcript, the page's own cards", .serialized)
struct AgentPaneMetalPageLiveTests {
    private typealias Replay = AgentPaneMetalPageReplay
    private typealias Reader = AgentPaneMetalPageReaderTests
    private typealias Page = AgentPaneMetalPageMarkdownTests
    private typealias Solo = AgentPaneMetalSoloTests

    private static func card(_ height: Double) -> [String: Any] {
        ["b": "c", "as": "preview", "lang": "html", "label": "HTML", "code": "<p>Beds</p>", "live": ["id": "bed-1", "h": height] as [String: Any]]
    }

    /// A chat with Metal only whose first reply has a card `height` tall under a line, and beds enough under it to scroll.
    private func open(_ height: Double) async throws -> (Replay, URL) {
        let file = FileManager.default.temporaryDirectory.appending(path: "metal-live-\(UUID().uuidString).json")
        let chat = try Replay(nil, solo: Solo.store(file: file))
        chat.pane.setFrameSize(Solo.frame.size)
        try #require(chat.pane.page).frame = Solo.frame
        let rows = [Page.reply("r", [Page.paragraph("The beds:"), Self.card(height), Page.paragraph("Water them.")]),
                    Page.reply("more", (0..<60).map { Page.paragraph("Bed \($0)") })]
        await chat.takes(try Reader.whole(rows, session: chat.session, list: 1))
        scroll(chat, to: 0)
        return (chat, file)
    }

    private func scroll(_ chat: Replay, to offset: Double) {
        chat.side.view.surface.viewport.setOffset(offset, byReader: true)
        chat.side.view.setNeedsRedraw()
        chat.frame()
    }

    private func drew(_ chat: Replay, _ n: Int) async {
        let said: JSONValue = .object(["n": .number(Double(n)), "drawn": .array([.object(["id": .string("bed-1"), "h": .number(200)])])])
        _ = try? await chat.pane.pageEvents?.call(AgentPageOps.namespace + "pane.metalRows", params: .object(["live": said]), context: Replay.context)
    }

    /// A picture of the page at 2x, red where `rect` of it is and blue elsewhere.
    private static func picture(red rect: CGRect) throws -> CGImage {
        let size = Solo.frame.size
        let context = try #require(CGContext(data: nil, width: Int(size.width) * 2, height: Int(size.height) * 2, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.scaleBy(x: 2, y: 2)
        context.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        context.fill(CGRect(x: rect.minX, y: size.height - rect.maxY, width: rect.width, height: rect.height))
        return try #require(context.makeImage())
    }

    /// The rows of `image`, from its top, that are red at their middle and at both ends.
    private static func red(_ image: CGImage) throws -> [Bool] {
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        try bytes.withUnsafeMutableBytes { raw in
            let context = try #require(CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                                 space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return (0..<height).map { row in
            [0, width / 2, width - 1].allSatisfy { bytes[(row * width + $0) * 4] > 250 && bytes[(row * width + $0) * 4 + 2] < 5 }
        }
    }

    /// The page is told where the card is once the transcript rests, the view opens there once the page drew it, and shuts with the
    /// first frame that moves it.
    @Test(.timeLimit(.minutes(1))) func theRoomIsOpenWhileTheTranscriptRests() async throws {
        let (chat, file) = try await open(200)
        defer { try? FileManager.default.removeItem(at: file) }
        let view = chat.side.view, live = chat.side.rows.live
        let (shots, shot) = AsyncStream.makeStream(of: Void.self)
        live.pictures.shoot = { _ in shot.yield(); return nil }
        let card = try #require(view.surface.liveCards.first)
        let told = try #require(try await chat.said("live") as? [String: Any]), n = try #require(told["n"] as? Int)
        let at = try #require((told["at"] as? [[String: Any]])?.first)
        #expect(told["rests"] as? Bool == true && at["id"] as? String == "bed-1")
        let page = AgentPaneMetalPageRows.onPage(card.rect, of: view, in: chat.pane)
        #expect([at["x"], at["y"], at["w"]].map { $0 as? Double } == [page[0], page[1], page[2]])
        // Nothing opens before the page drew it, nor for an answer to an earlier word.
        #expect(view.openings.isEmpty)
        await drew(chat, n - 1)
        #expect(view.openings.isEmpty)
        await drew(chat, n)
        #expect(view.openings == [.init(rect: view.inView(card.rect.insetBy(dx: -1, dy: -1)))])
        #expect(!chat.pane.metalPlaces.contains { $0.contains(chat.pane.convert(CGPoint(x: card.rect.midX, y: card.rect.midY), from: view)) })
        // It is pictured once it had the time to load.
        for await _ in shots { break }

        scroll(chat, to: 40)
        #expect(view.openings.isEmpty)
        let moved = try #require(try await chat.said("live") as? [String: Any])
        #expect(moved["rests"] as? Bool == false && moved["n"] as? Int == n + 1)
        // An answer that comes late opens nothing.
        await drew(chat, n)
        await drew(chat, n + 1)
        #expect(view.openings.isEmpty)
        let again = try #require(try await chat.said("live") as? [String: Any])
        #expect(again["rests"] as? Bool == true && again["n"] as? Int == n + 2)
        #expect(((again["at"] as? [[String: Any]])?.first?["y"] as? Double).map { abs($0 - page[1] + 40) < 0.02 } == true)
    }

    /// The picture is the card alone, whole though the view showed it in two parts, and none is taken of what lies under a menu.
    @Test(.timeLimit(.minutes(1))) func aCardIsPicturedPartByPart() async throws {
        let (chat, file) = try await open(700)
        defer { try? FileManager.default.removeItem(at: file) }
        let side = chat.side, live = side.rows.live.pictures
        func shoot() async throws {
            let card = try #require(side.view.surface.liveCards.first)
            let at = AgentPaneMetalPageRows.onPage(card.rect, of: side.view, in: chat.pane)
            let image = try Self.picture(red: CGRect(x: at[0], y: at[1], width: at[2], height: at[3]).insetBy(dx: -1, dy: -1))
            live.shoot = { _ in image }
            await live.take([card], side, chat.pane) { true }
        }
        try await shoot()
        let part = try Self.red(try #require(live.kept.first).picture.image)
        #expect(live.kept.map(\.id) == ["bed-1"] && part.count == 1404 && part.first == true && part.last == false)
        scroll(chat, to: 200)
        try await shoot()
        let whole = try Self.red(try #require(live.kept.first).picture.image)
        #expect(live.kept.count == 1 && whole.count == 1404 && whole.allSatisfy { $0 })
        // Moved on while the page was pictured: that picture is of nothing.
        var asked = 0
        live.shoot = { _ in asked += 1; return nil }
        await live.take(side.view.surface.liveCards, side, chat.pane) { false }
        #expect(asked == 1 && live.kept.count == 1)
    }
}
#endif
