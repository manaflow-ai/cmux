#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileAgentChat

/// Chat engine D (`chat.engine` = D): the transcript as one TextKit 2 document. Its rows are the
/// current engine's rows in order; each message row is one VoiceOver element with Copy (and Retry on
/// an answer); a selection across messages copies their text; every card laid out near what shows
/// has its view at its attachment's frame (the blank cards of the first build); a card scrolled far
/// away gives its view back for the next card (a fling made one view per card it passed).
@MainActor @Suite(.serialized) struct EngineDDocumentTests {
    static func turn(_ n: Int) -> [AgentSessionEvent] {
        let at = SmoothChatTests.at
        var call = ACPToolCall(id: "c\(n)", title: "Read file \(n).swift", kind: .read, status: .completed, content: [])
        call.startedAt = at
        return [
            .userMessage(text: "prompt \(n)", promptId: "p\(n)", turnId: "t\(n)", attachments: [], at: at),
            .turnStarted(turnId: "t\(n)", at: at),
            .update(.toolCall(call)),
            .update(.agentMessageChunk(text: "Answer \(n) first paragraph.\n\nAnswer \(n) second paragraph.\n", messageId: "m\(n)")),
            .turnResult(turnId: "t\(n)", status: .completed, errorText: nil, at: at),
        ]
    }

    struct Rig {
        let controller: EngineDController
        let window: UIWindow
        var document: EngineDDocument { controller.document }
        var textView: EngineDTextView { controller.textView }
    }

    static func rig(turns: Int) async throws -> Rig {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0 ..< turns).flatMap(turn)))
        let surface = AgentChatSurface()
        let context = ChatEngineContext(
            store: store, surface: surface, placement: .owned, topInset: nil, onUserScroll: nil,
            configureRows: { _ in }, empty: AnyView(EmptyView()), dock: AnyView(Color.clear.frame(height: 96)),
            jump: AnyView(EmptyView()))
        let controller = EngineDController(context)
        controller.update(store: store)
        let scene = UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: .zero)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let rig = Rig(controller: controller, window: window)
        await ChatMathScrollFrameTests.wait(seconds: 5, in: window) { !rig.document.ids.isEmpty }
        try #require(!rig.document.ids.isEmpty, "the document built no rows")
        return rig
    }

    @Test func rowsAreTheCurrentEnginesRowsInOrder() async throws {
        let rig = try await Self.rig(turns: 6)
        let ids = rig.document.ids
        #expect(ids.count == Set(ids).count, "a row id twice: \(ids)")
        // Each turn's prompt comes before its answer's blocks.
        for n in 0 ..< 6 {
            let prompt = try #require(ids.firstIndex(of: rig.document.promptRowID(turn: "t\(n)")))
            let answer = try #require(ids.firstIndex { rig.document.rows[$0].map { row in
                if case .block(let id, _) = row.kind { id == "m\(n)" } else { false }
            } ?? false })
            #expect(prompt < answer)
        }
    }

    @Test func eachMessageRowIsOneElementWithItsActions() async throws {
        let rig = try await Self.rig(turns: 4)
        let elements = (rig.textView.accessibilityElements ?? []).compactMap { $0 as? EngineDRowElement }
        let prompt = try #require(elements.first { $0.accessibilityIdentifier == "chat.row.\(rig.document.promptRowID(turn: "t3"))" })
        #expect(prompt.accessibilityLabel?.contains("prompt 3") == true)
        let promptActions = (prompt.accessibilityCustomActions ?? []).map(\.name)
        #expect(promptActions.contains("Copy"))
        let answer = try #require(elements.first { $0.accessibilityLabel?.contains("Answer 3 first paragraph") == true })
        let answerActions = (answer.accessibilityCustomActions ?? []).map(\.name)
        #expect(answerActions.contains("Copy"))
        #expect(answerActions.contains("Retry"))
    }

    @Test func aSelectionAcrossMessagesCopiesTheirText() async throws {
        let rig = try await Self.rig(turns: 3)
        let all = NSRange(location: 0, length: rig.textView.textStorage.length)
        let text = rig.document.copyText(in: all)
        #expect(text.contains("prompt 1"))
        #expect(text.contains("Answer 1 first paragraph."))
        #expect(text.contains("Answer 2 second paragraph."))
        #expect(!text.contains("\u{FFFC}"))
    }

    @Test func everyCardNearWhatShowsHasItsViewAtItsAttachment() async throws {
        let rig = try await Self.rig(turns: 8)
        await ChatMathScrollFrameTests.frames(rig.window, 10)
        let shown = rig.textView.bounds.insetBy(dx: 0, dy: -rig.textView.bounds.height)
        var cards = 0
        for (id, frame) in rig.document.laidOutRows(in: rig.textView.bounds) where rig.document.isCard(id) {
            guard let view = rig.document.cardView(for: id) else {
                Issue.record("card \(id) laid out at \(frame) has no view")
                continue
            }
            cards += 1
            #expect(view.superview === rig.textView, "card \(id) is not in the text view")
            #expect(shown.intersects(view.frame))
            #expect(abs(view.frame.minY - frame.minY) < 1, "card \(id) drawn at \(view.frame.minY), its row at \(frame.minY)")
            #expect(view.frame.height > 1)
        }
        #expect(cards > 0, "no card on screen")
    }

    /// Every card view in the text view sits at its own row's frame, after the document laid out
    /// rows above and below while the reader went back through the chat: a view an earlier pass
    /// placed is never left over rows that moved in since (the looks run at b092607d showed prompt
    /// bubbles stacked over answer text).
    @Test func noCardViewIsLeftWhereAnEarlierPassPutIt() async throws {
        let rig = try await Self.rig(turns: 60)
        await ChatMathScrollFrameTests.frames(rig.window, 5)
        for step in 0 ..< 12 {
            rig.controller.scrollTranscript(toContentY: max(0, rig.textView.contentSize.height - CGFloat(step + 2) * rig.textView.bounds.height * 0.7), animated: false)
            await ChatMathScrollFrameTests.frames(rig.window, 2)
            for view in rig.textView.subviews.compactMap({ $0 as? EngineDRowView }) {
                let id = try #require(view.attachment?.rowID, "a card view in the text view has no row")
                let frame = try #require(rig.document.frame(of: id), "card \(id) is not in the document")
                #expect(abs(view.frame.minY - frame.minY) < 1, "card \(id) drawn at \(view.frame.minY), its row now at \(frame.minY) (step \(step))")
            }
        }
    }

    @Test func cardsFarAwayGiveTheirViewsBack() async throws {
        let rig = try await Self.rig(turns: 60)
        await ChatMathScrollFrameTests.frames(rig.window, 5)
        for step in 0 ..< 40 {
            rig.controller.scrollTranscript(toContentY: max(0, rig.textView.contentSize.height - CGFloat(step + 2) * rig.textView.bounds.height), animated: false)
            await ChatMathScrollFrameTests.frames(rig.window, 1)
            if rig.textView.contentOffset.y <= -rig.textView.contentInset.top + 1 { break }
        }
        let counters = rig.controller.benchCounters
        let made = counters["cardsMade"] ?? 0
        let reused = counters["cardsReused"] ?? 0
        #expect(reused > 0, "no card view was reused (made \(made))")
        let inTextView = rig.textView.subviews.filter { $0 is EngineDRowView }.count
        #expect(inTextView < 60, "\(inTextView) card views in the text view after scrolling the chat")
    }
}
#endif
