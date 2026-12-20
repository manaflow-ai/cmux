@testable import CmuxNextSidebar
import Foundation
import Testing

/// A group's folds reach the daemon in the order of the clicks, the window draws each click at once, and a group
/// opened right after a fold never draws folded again.
///
/// Read from the code, 2026-12-09. A group folded and opened again before the fold's echo was back (a second click on
/// its arrow, or New Workspace on one of its members, which opens the group at the press) had two holes. The look of
/// the open was held only until the next rows pass, whose rows still carried the fold from before both clicks, which
/// equals the look: the fold's echo then folded the group until the open's echo opened it again. And both writes
/// were out at once with nothing to order them on their way, so the daemon could keep the fold.
///
/// The window here is the window's own parts without the app: the model its list draws, the rows pass
/// (`SidebarRows.show`: the live rows, then the held folds over them) and its fold path (`SidebarBridge.handle`: the
/// click's look at once, then the document's write). One line per case:
/// `FOLD-ORDER case=... asked=... drawn=... confirmed=... held=0|1`.
@MainActor @Suite(.serialized, .timeLimit(.minutes(1)))
struct SidebarDocFoldOrderTests {
    /// Group `g_1` (One, first) or `g_2` (Two, second) as the document holds it.
    static func group(_ id: String, collapsed: Bool) -> String {
        let (order, name) = id == "g_1" ? ("a", "One") : ("b", "Two")
        return #"{"id":"\#(id)","section":"sec_m_s-local","order":"\#(order)","body":{"type":"group","name":"\#(name)","collapsed":\#(collapsed)}}"#
    }

    /// One machine's list: groups `g_1` (holding workspace a) and `g_2`, folded as `folds` says.
    static func document(folds: [String: Bool], revision: UInt64) -> Data {
        Data(#"""
        {"revision":"\#(revision)","sections":[{"id":"sec_m_s-local","kind":{"type":"machine","session_id":"s-local"}}],
         "items":[\#(group("g_1", collapsed: folds["g_1"] ?? false)), \#(group("g_2", collapsed: folds["g_2"] ?? false)),
                  {"id":"w_a","section":"sec_m_s-local","parent":"g_1","order":"a","body":{"type":"workspace","ref":{"session_id":"s-local","workspace_id":"a"}}}]}
        """#.utf8)
    }

    /// The batch that echoes the change of `key`: group `id` folded to `collapsed`, and nothing else.
    static func batch(_ id: String, collapsed: Bool, revision: UInt64, key: String) -> Data {
        Data("""
        {"idempotency_key":"\(key)","changes":[{"kind":"state_upsert","resource":"sidebar_doc","id":"doc","value":{"revision":"\(revision)","previous_revision":"\(revision - 1)"}},
                    {"kind":"state_upsert","resource":"sidebar_item","id":"\(id)","value":\(group(id, collapsed: collapsed))}]}
        """.utf8)
    }

    /// The daemon side. It holds each fold asked of it until the test answers it (`answer`), oldest first, or answers
    /// every ask at once the same way (`always`). An answered fold that changes what it holds reaches the store as a
    /// batch before its reply, as the daemon commits a change before it answers it.
    @MainActor final class Remote: SidebarDocRemote {
        enum Answer: Sendable { case answered, refused, silent }
        struct Ask { var group: String; var collapsed: Bool; var key: String }

        weak var store: SidebarDocStore?
        var always: Answer?
        /// Each ask, in the order they arrived.
        private(set) var asks: [Ask] = []
        /// The fold each ask carried, in the order they arrived.
        var asked: [Bool] { asks.map(\.collapsed) }
        private var holds: [String: Bool] = [:]
        private var revision: UInt64 = 1
        private var waiting: [(ask: Int, resume: CheckedContinuation<Void, Never>)] = []
        private var answers: [Int: (answer: Answer, revision: UInt64?)] = [:]

        var isAvailable: Bool { true }
        func get() async throws -> Data { SidebarDocFoldOrderTests.document(folds: holds, revision: revision) }
        func move(_ items: [String], to target: SidebarDocTarget, key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func pin(_ items: [String], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func unpin(_ items: [String], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }
        func adopt(_ refs: [SidebarDocWorkspaceRef], key: String) async throws -> SidebarDocReply { throw SidebarDocUnsettled() }

        func apply(ops: Data, key: String) async throws -> SidebarDocReply {
            let op = ((try? JSONSerialization.jsonObject(with: ops)) as? [[String: Any]])?.first
            let ask = asks.count
            asks.append(Ask(group: op?["id"] as? String ?? "", collapsed: (op?["patch"] as? [String: Any])?["collapsed"] as? Bool ?? false, key: key))
            if let always {
                settle(ask, always)
            } else {
                await withCheckedContinuation { (resume: CheckedContinuation<Void, Never>) in waiting.append((ask, resume)) }
            }
            let (answer, changed) = answers[ask] ?? (.silent, nil)
            switch answer {
            case .answered:
                let inverse = changed == nil ? "[]" : #"[{"op":"group.update","id":"\#(asks[ask].group)","patch":{"collapsed":\#(!asks[ask].collapsed)}}]"#
                return SidebarDocReply(revision: changed ?? revision, inverse: Data(inverse.utf8))
            case .refused: throw SidebarMirror.Refusal(code: "unknown_item")
            case .silent: throw SidebarDocUnsettled()
            }
        }

        /// The asks not answered yet.
        var unanswered: Int { waiting.count }

        /// Answers the oldest ask that waits.
        func answer(_ answer: Answer) {
            let next = waiting.removeFirst()
            settle(next.ask, answer)
            next.resume.resume()
        }

        /// What the daemon does with ask `ask`: an answered fold it does not hold yet is applied and echoed.
        private func settle(_ ask: Int, _ answer: Answer) {
            let fold = asks[ask]
            guard answer == .answered, (holds[fold.group] ?? false) != fold.collapsed else {
                answers[ask] = (answer, nil)
                return
            }
            holds[fold.group] = fold.collapsed
            revision += 1
            answers[ask] = (answer, revision)
            store?.receive(batch: SidebarDocFoldOrderTests.batch(fold.group, collapsed: fold.collapsed, revision: revision, key: fold.key))
        }
    }

    /// One window on the store: the model, the rows pass and the fold path of group `g_1`.
    @MainActor final class Window {
        static let group = GroupID("g_1")
        let store: SidebarDocStore
        let model: SidebarModel
        private var edits: SidebarRowEdits!
        /// The rows as the document's confirmed folds give them (the window's live rows).
        private var live: [SidebarSection]
        /// The folds of the group the window was told the document confirmed, in order.
        private(set) var confirmed: [Bool] = []

        init(store: SidebarDocStore) {
            self.store = store
            let rows = SidebarGroup(id: Self.group, name: "One", workspaces: [SidebarWorkspace(id: WorkspaceID("a"), title: "a")])
            live = [SidebarSection(kind: .machine(SidebarMachine(id: .local, name: "This Mac", kind: .local)), nodes: [.group(rows)])]
            model = SidebarModel(sections: live)
            edits = SidebarRowEdits(model: model, redraw: { [weak self] in self?.show() },
                                    confirmedFold: { [weak self] group, collapsed in if group == Self.group { self?.confirm(collapsed) } })
            edits.followFolds(of: store)
        }

        /// Whether the list draws the group folded.
        var drawn: Bool { model.group(Self.group)?.isCollapsed ?? false }

        /// Whether the window still holds a look of the group over its rows.
        var holdsALook: Bool { edits.holdsFold(Self.group, collapsed: true) || edits.holdsFold(Self.group, collapsed: false) }

        /// One click on the group's arrow.
        func click() {
            let shown = drawn
            edits.foldShown(Self.group, collapsed: !shown)
            store.setGroupCollapsed(Self.group.rawValue, !shown) { [weak self] in self?.edits.dropFold(Self.group) }
        }

        /// A rows pass, as any change of the list brings: a new workspace's row, a row's close.
        func show() {
            var sections = edits.applying(to: live)
            edits.applyFolds(to: &sections)
            model.setSections(sections)
        }

        private func confirm(_ collapsed: Bool) {
            confirmed.append(collapsed)
            guard let (s, n) = SidebarEdits.locateGroup(Self.group, in: live), case var .group(group) = live[s].nodes[n] else { return }
            group.isCollapsed = collapsed
            live[s].nodes[n] = .group(group)
        }
    }

    /// A window on a loaded document that holds both groups open.
    static func launched() async throws -> (Remote, Window) {
        let remote = Remote()
        let store = SidebarDocStore(remote: remote)
        remote.store = store
        store.refresh()
        await store.settled()
        try #require(store.isActive, "the store did not load the document: \(store.pendingDescription)")
        return (remote, Window(store: store))
    }

    /// Waits until `done`, for two seconds at most: the store's sends and the window's echoes run in their own tasks.
    static func wait(_ what: @autoclosure () -> String, until done: @MainActor () -> Bool) async throws {
        for _ in 0..<400 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(done(), "\(what())")
    }

    static func line(_ name: String, _ remote: Remote, _ window: Window) {
        print("FOLD-ORDER case=\(name) asked=\(remote.asked) drawn=\(window.drawn) confirmed=\(window.confirmed) held=\(window.holdsALook ? 1 : 0)")
    }

    /// The group folded, opened again, and a rows pass, all before the fold's echo: the state every case below
    /// starts from. The fold is then answered, and its echo reaches the window.
    static func foldedThenOpened(_ name: String) async throws -> (Remote, Window) {
        let (remote, window) = try await launched()
        window.click()
        window.click()
        window.show()
        #expect(window.drawn == false, "the open was not drawn at its click")
        try await wait("the fold's write did not go out") { !remote.asked.isEmpty }
        remote.answer(.answered)
        try await wait("the fold's echo did not reach the window: \(window.confirmed)") { window.confirmed == [true] }
        line(name + "-fold-echoed", remote, window)
        #expect(window.drawn == false, "the fold's echo folded the group that was opened after it")
        try await wait("the open's write did not go out after the fold's answer: \(remote.asked)") { remote.asked.count == 2 }
        #expect(remote.asked == [true, false], "the daemon was asked \(remote.asked), not the fold and then the open")
        return (remote, window)
    }

    /// The look never waits, and the order: three clicks while the first write is unanswered.
    @Test func threeClicksDuringOneWriteDrawEachAndSendTheFirstThenOnlyTheNewest() async throws {
        let (remote, window) = try await Self.launched()
        var drawn: [Bool] = []
        for _ in 0..<3 {
            window.click()
            drawn.append(window.drawn)
        }
        try await Self.wait("the first click's write did not go out") { !remote.asked.isEmpty }
        try? await Task.sleep(for: .milliseconds(50)) // a write that must wait has its chance to go out
        Self.line("three-clicks", remote, window)
        #expect(drawn == [true, false, true], "the drawn fold did not follow each click: \(drawn)")
        #expect(remote.asked == [true], "a later click's write went out while the first was unanswered: \(remote.asked)")
        remote.answer(.answered)
        try await Self.wait("the newest click's write did not go out after the first's answer: \(remote.asked)") { remote.asked.count == 2 }
        remote.answer(.answered)
        await window.store.settled()
        try await Self.wait("a look is still held after every write was answered") { !window.holdsALook }
        Self.line("three-clicks-answered", remote, window)
        #expect(remote.asked == [true, true], "the daemon was asked \(remote.asked): not the first click's fold and then only the newest's")
        #expect(window.drawn == true, "the group is not drawn as the last click left it")
    }

    /// Answered: the group stays open through the fold's echo, and the open's echo ends the hold.
    @Test func aGroupOpenedRightAfterAFoldNeverDrawsFoldedAgain() async throws {
        let (remote, window) = try await Self.foldedThenOpened("answered")
        remote.answer(.answered)
        await window.store.settled()
        try await Self.wait("the open's echo did not reach the window: \(window.confirmed)") { window.confirmed == [true, false] }
        Self.line("answered", remote, window)
        #expect(window.drawn == false, "the group is not open after the open was answered")
        #expect(!window.holdsALook, "a look is still held after the open's echo")
    }

    /// Refused: the hold leaves, and the group is drawn as the document holds it (folded, by the fold's echo).
    @Test func aRefusedOpenAfterAFoldEndsAsTheDocumentHoldsIt() async throws {
        let (remote, window) = try await Self.foldedThenOpened("refused")
        remote.answer(.refused)
        await window.store.settled()
        try await Self.wait("a look is still held after the refusal") { !window.holdsALook }
        Self.line("refused", remote, window)
        #expect(remote.asked == [true, false], "a refused open was asked again: \(remote.asked)")
        #expect(window.drawn == true, "after the refusal the group is not drawn as the document holds it, folded")
    }

    /// Given up: no ask for the open is answered, at the click or after any of the loads that send it again. The hold
    /// leaves at the end, and the group is drawn as the document holds it.
    @Test func anOpenNobodyAnswersAfterAFoldEndsAsTheDocumentHoldsIt() async throws {
        let (remote, window) = try await Self.foldedThenOpened("given-up")
        remote.always = .silent
        remote.answer(.silent)
        await window.store.settled()
        try await Self.wait("a look is still held after the last load") { !window.holdsALook }
        Self.line("given-up", remote, window)
        #expect(remote.asked.count == 17, "the fold, then the open four times and four more after each of three loads, were expected: \(remote.asked.count)")
        #expect(window.drawn == true, "after the open was given up the group is not drawn as the document holds it, folded")
    }

    /// One fold of a GROUP at a time: another group's fold does not wait behind it.
    @Test func aFoldOfAnotherGroupDoesNotWait() async throws {
        let (remote, window) = try await Self.launched()
        window.store.setGroupCollapsed("g_1", true) {}
        window.store.setGroupCollapsed("g_2", true) {}
        try await Self.wait("both groups' folds did not go out: \(remote.asks.map(\.group))") { remote.asks.count == 2 }
        Self.line("two-groups", remote, window)
        #expect(Set(remote.asks.map(\.group)) == ["g_1", "g_2"], "the folds asked were of \(remote.asks.map(\.group))")
        remote.answer(.answered)
        remote.answer(.answered)
        await window.store.settled()
        #expect(remote.unanswered == 0)
    }
}
