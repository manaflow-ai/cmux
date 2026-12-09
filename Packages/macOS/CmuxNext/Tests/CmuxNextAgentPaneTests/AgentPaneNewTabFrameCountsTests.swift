import AppKit
@testable import CmuxNextAgentPane
import Testing

/// The kept New Tab pictures by count (`AgentPaneNewTabFrame.Counts`, `debug.new_tab state` "pictures"): what a
/// change of the chat list or of the picked model drops, and what a page that has not drawn in its pane finds when
/// it asks for a cover. Counters only, no behavior: a bench reads them around a Cmd-T and over a minute of
/// streaming chats, to say how often an open found no picture and why.
@MainActor
struct AgentPaneNewTabFrameCountsTests {
    private static let whole = CGSize(width: 1000, height: 800), split = CGSize(width: 500, height: 400)

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    /// The first page of the chat list answered `model`'s page, drawn as `design`.
    private func answer(_ design: String, to model: AgentPaneModel, in frames: AgentPaneNewTabFrame) {
        frames.chatsAnswered(.init(chats: [], nextCursor: nil, ready: true, enabled: true, design: design),
                             query: .init(text: nil, cursor: nil, limit: 50), to: model)
    }

    @Test func aChangeOfTheChatListDropsEveryKeptPictureAndIsOneDrop() {
        let frames = AgentPaneNewTabFrame(), model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        frames.pageMade(model)
        answer("a", to: model, in: frames)
        // The first answer sets the list: a change, with nothing kept to drop.
        #expect(frames.counts.chatChanges == 1)
        #expect(frames.counts.drops == 0)
        frames.store(NSImage(size: Self.whole), size: Self.whole, appearance: .darkAqua, generation: frames.generation)
        frames.store(NSImage(size: Self.split), size: Self.split, appearance: .darkAqua, generation: frames.generation)
        #expect(frames.report["kept"] == 2)
        // The same list again changes nothing.
        answer("a", to: model, in: frames)
        #expect(frames.counts.chatChanges == 1)
        #expect(frames.report["kept"] == 2)
        // Another list: both pictures go, in one drop.
        answer("b", to: model, in: frames)
        #expect(frames.counts.chatChanges == 2)
        #expect(frames.counts.drops == 1)
        #expect(frames.counts.dropped == 2)
        #expect(frames.report["kept"] == 0)
        // A change with nothing kept is no drop.
        answer("c", to: model, in: frames)
        #expect(frames.counts.chatChanges == 3)
        #expect(frames.counts.drops == 1)
        #expect(frames.counts.stores == 2)
        #expect(frames.counts.modelChanges == 0)
        #expect(frames.report["generation"] == 3)
    }

    @Test func aPickedModelIsCountedApartFromTheChatList() {
        let frames = AgentPaneNewTabFrame(), model = AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent))
        frames.pageMade(model)
        frames.store(NSImage(size: Self.whole), size: Self.whole, appearance: nil, generation: frames.generation)
        frames.modelChanged(AgentPaneRememberedPick(agent: "claude", model: "one"), by: model)
        #expect(frames.counts.modelChanges == 1)
        #expect(frames.counts.chatChanges == 0)
        #expect(frames.counts.drops == 1)
        #expect(frames.counts.dropped == 1)
    }

    @Test func aCoverIsCountedByWhatThePageFound() {
        let frames = AgentPaneNewTabFrame(), kept = NSImage(size: Self.whole)
        #expect(frames.cover(size: Self.whole, appearance: .darkAqua) == nil)
        frames.store(kept, size: Self.whole, appearance: .darkAqua, generation: frames.generation)
        #expect(frames.cover(size: Self.whole, appearance: .darkAqua)?.image === kept)
        #expect(frames.cover(size: Self.split, appearance: .darkAqua) == nil)
        #expect(frames.counts.coverNone == 2)
        #expect(frames.counts.coverKept == 1)
        #expect(frames.report["cover_none"] == 2)
        // Looking a picture up without covering a pane with it is not a cover.
        _ = frames.image(size: Self.whole, appearance: .darkAqua)
        _ = frames.picture(size: Self.whole, appearance: .darkAqua)
        #expect(frames.counts.coverKept == 1)
    }

    /// A parked page's own picture (`AgentPageRedraw.rememberFrame`) covers its move while it shows today's list, and
    /// is refused, and counted, once the list changed after it was taken. The picture's store is the app's one
    /// (`AgentPaneNewTabFrame.shared`), which other suites of the process also change: a run in which one did so
    /// between the picture and its use proves nothing here and stops.
    @Test func aPagesOwnPictureIsRefusedAndCountedOnceTheListChanged() async throws {
        _ = NSApplication.shared
        let file = try #require(AgentPageTestRoot.page), shared = AgentPaneNewTabFrame.shared, size = CGSize(width: 913, height: 677)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost(), newTab: AgentPaneNewTab(kind: .agent)),
                                              source: .bundled(file), pageHost: false))
        defer {
            view.redraw.snapshotOverride = { nil }
            view.close()
        }
        view.frame = NSRect(origin: .zero, size: size)
        view.redraw.snapshotOverride = { NSImage(size: size) }
        shared.pageMade(view.model)
        let list = UUID().uuidString
        answer(list + "-a", to: view.model, in: shared)
        let today = shared.generation
        let remember: @MainActor () async -> Void = {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                view.redraw.rememberFrame(of: view, appearance: .darkAqua) { done.resume() }
            }
        }

        await remember()
        guard shared.generation == today else { return }
        let taken = shared.counts.coverOwn
        #expect(view.redraw.takeRememberedFrame(size: size, appearance: .darkAqua) != nil)
        #expect(shared.counts.coverOwn == taken + 1)
        // Taken once: a second ask finds none, and that is neither a cover nor a stale one.
        let before = shared.counts.ownStale
        #expect(view.redraw.takeRememberedFrame(size: size, appearance: .darkAqua) == nil)
        #expect(shared.counts.ownStale == before)
        #expect(shared.counts.coverOwn == taken + 1)

        await remember()
        guard shared.generation == today else { return }
        answer(list + "-b", to: view.model, in: shared)
        #expect(view.redraw.takeRememberedFrame(size: size, appearance: .darkAqua) == nil)
        #expect(shared.counts.ownStale == before + 1)
    }
}
