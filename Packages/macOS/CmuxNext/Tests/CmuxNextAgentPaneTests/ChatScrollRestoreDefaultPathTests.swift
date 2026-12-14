import CmuxNextPages
import CmuxNextSettings
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// cx-6bgzj on the host a chat actually opens on. `ChatScrollRestoreTests` covers the shared page
/// host (``AgentPageProvider``), but `agent.pageHost` is off by default, so an agent pane's page
/// talks to the pane's own host (``AgentPaneBridge``) instead, and that is the path a reader is on.
/// The page sends the same two ops either way — `callNative` falls back to the `agentSession`
/// handler when there is no page client — so this holds that path to the same promise: a chat the
/// reader left in the middle reopens there.
///
/// What the pane's own host was missing is the chat's *durable* place. A tab open at a clean quit
/// already came back where it was, through its wake state (`AgentPaneWakeState`, which goes
/// straight to `window.cmuxAcpmuxActions` and so needed neither host); the per-chat store these
/// ops write is what survives a crash, and what a different tab — or a tab closed and opened
/// again — reads.
@Suite(.serialized)
@MainActor
struct ChatScrollRestoreDefaultPathTests {
    /// What the pane's own host answers the page, as ``AgentPaneBridge`` routes it.
    static func call(_ method: String, _ params: [String: Any]) -> [String: Any] {
        AgentPaneScrollAnchors.reply(to: method, params: params)
    }

    static func value(_ reply: [String: Any]) -> Any? {
        #expect(reply["ok"] as? Bool == true, "the host refused the request: \(reply)")
        return reply["value"]
    }

    @Test func aChatReopensWhereItRestedWithThePageHostOff() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchors-bridge-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = AgentPaneStateFiles()
        defer {
            AgentPaneScrollAnchors.shared = nil
            try? FileManager.default.removeItem(at: directory)
        }
        // This run: the reader scrolls chat s-1 up and it rests on row user-42.
        AgentPaneScrollAnchors.shared = AgentPaneScrollAnchors(directory: directory, files: files)
        _ = Self.value(Self.call("chat.scrollAnchor", ["sessionId": "s-1", "rowId": "user-42", "offset": 120.5]))

        // A fresh store — the next run after a crash, or another tab in this one — reads it back,
        // for that chat only.
        AgentPaneScrollAnchors.shared = AgentPaneScrollAnchors(directory: directory, files: files)
        let place = Self.value(Self.call("chat.scrollAnchor.get", ["sessionId": "s-1"])) as? [String: Any]
        #expect(place?["rowId"] as? String == "user-42")
        #expect(place?["offset"] as? Double == 120.5)
        #expect(Self.value(Self.call("chat.scrollAnchor.get", ["sessionId": "s-2"])) is NSNull)

        // Back at the latest message: the place is forgotten, so the chat opens following the reply.
        _ = Self.value(Self.call("chat.scrollAnchor", ["sessionId": "s-1", "rowId": NSNull(), "offset": 0]))
        AgentPaneScrollAnchors.shared = AgentPaneScrollAnchors(directory: directory, files: files)
        #expect(Self.value(Self.call("chat.scrollAnchor.get", ["sessionId": "s-1"])) is NSNull)
    }

    /// A place carries the record its row was made by (`seq`), so a reopen reads the page around it
    /// before it draws, never the newest page first and then scrolled up to it (Leo, 2026-12-10). A
    /// place kept before it was carried (no `seq`) still reads back, without one.
    @Test func aPlaceKeepsItsRowsRecordAndAnOldOneStillReads() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchors-seq-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = AgentPaneStateFiles()
        defer {
            AgentPaneScrollAnchors.shared = nil
            try? FileManager.default.removeItem(at: directory)
        }
        AgentPaneScrollAnchors.shared = AgentPaneScrollAnchors(directory: directory, files: files)
        _ = Self.value(Self.call("chat.scrollAnchor", ["sessionId": "s-1", "rowId": "user-361", "offset": 58.75, "seq": 361]))
        _ = Self.value(Self.call("chat.scrollAnchor", ["sessionId": "s-2", "rowId": "user-7", "offset": 3]))
        AgentPaneScrollAnchors.shared = AgentPaneScrollAnchors(directory: directory, files: files)
        let kept = Self.value(Self.call("chat.scrollAnchor.get", ["sessionId": "s-1"])) as? [String: Any]
        #expect(kept?["rowId"] as? String == "user-361")
        #expect(kept?["seq"] as? Int == 361)
        let old = Self.value(Self.call("chat.scrollAnchor.get", ["sessionId": "s-2"])) as? [String: Any]
        #expect(old?["rowId"] as? String == "user-7")
        #expect(old?["seq"] == nil)
        #expect(AgentPaneScrollAnchor(rowId: "user-361", offset: 58.75, seq: 361).pageObject["seq"] == .number(361))
        #expect(AgentPaneScrollAnchor(rowId: "user-7", offset: 3).pageObject["seq"] == nil)
        // A file written before places carried a record decodes as before.
        let decoded = try JSONDecoder().decode(AgentPaneScrollAnchor.self, from: Data(#"{"rowId":"r","offset":1}"#.utf8))
        #expect(decoded == AgentPaneScrollAnchor(rowId: "r", offset: 1))
    }

    /// A sidebar open adopts the spare page, which awaited `chat.scrollAnchor.get` (a host round trip
    /// raced against 250 ms) before its switch could draw. The adopt event carries the tab's place
    /// instead, as it carries the chat's tail: the place the tab left, null when none is kept (the
    /// chat opens at its latest message), and nothing at all with no store, so the page asks as before.
    @Test func theAdoptEventCarriesWhereTheTabLeftTheChat() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchors-adopt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            AgentPaneScrollAnchors.shared = nil
            try? FileManager.default.removeItem(at: directory)
        }
        func detail(_ session: String, tab: String?) throws -> JSONValue {
            let text = AgentPaneView.adoptEventDetail(session: session, revealTurn: nil, tail: nil,
                                                      place: AgentPaneView.adoptedPlace(session: session, tab: tab))
            return try #require(JSONValue(foundation: try JSONSerialization.jsonObject(with: Data(text.utf8))))
        }
        AgentPaneScrollAnchors.shared = nil
        #expect(try detail("s-1", tab: "tab-a") == .object(["sessionId": .string("s-1")]))

        let anchors = AgentPaneScrollAnchors(directory: directory, files: AgentPaneStateFiles())
        AgentPaneScrollAnchors.shared = anchors
        anchors.remember(AgentPaneScrollAnchor(rowId: "user-42", offset: 120.5), for: "s-1", tab: "tab-a")
        anchors.remember(AgentPaneScrollAnchor(rowId: "user-7", offset: 3), for: "s-1", tab: "tab-b")
        #expect(try detail("s-1", tab: "tab-a")["scrollAnchor"] == .object(["rowId": .string("user-42"), "offset": .number(120.5)]))
        #expect(try detail("s-1", tab: "tab-b")["scrollAnchor"] == .object(["rowId": .string("user-7"), "offset": .number(3)]))
        // A chat with no place kept says so: the page opens it at its latest message without asking.
        #expect(try detail("s-2", tab: "tab-a") == .object(["sessionId": .string("s-2"), "scrollAnchor": .null]))
    }

    /// A host that answers the handshake it was made with, for chat `sessionId` when the page has one.
    private actor PlaceHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake {
            let connection = AcpmuxConnection(url: URL(string: "ws://127.0.0.1:1/")!, dashboardToken: "t", localAppToken: nil)
            return AgentPaneHandshake.acpmux(connection, sessionId: sessionId)
        }
    }

    /// A fresh page awaited `chat.scrollAnchor.get` (a host round trip raced against 250 ms) before
    /// its client connected to acpmux. Its handshake carries the tab's place instead, as the adopt
    /// event does: the place the tab left, an empty object when none is kept (the chat opens at its
    /// latest message), and no `place` at all with no store or no chat, so the page asks as before.
    /// On a store of its own, never the app's: the reply's own read is the test below.
    @Test func aHandshakesPlaceIsWhereTheTabLeftTheChat() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchors-place-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        /// The handshake's `place` as the page gets it, for chat `session` in tab `tab`.
        func place(_ session: String?, tab: String?, in anchors: AgentPaneScrollAnchors?) throws -> [String: Any]? {
            var handshake = AgentPaneHandshake(transport: .acpmuxBridge, sessionId: session)
            handshake.place = AgentPaneHandshake.Place(session: session, tab: tab, in: anchors)
            return try #require(Self.value(AgentPaneReply.handshake(handshake)) as? [String: Any])["place"] as? [String: Any]
        }
        let anchors = AgentPaneScrollAnchors(directory: directory, files: AgentPaneStateFiles())
        anchors.remember(AgentPaneScrollAnchor(rowId: "user-42", offset: 120.5), for: "s-1", tab: "tab-a")
        anchors.remember(AgentPaneScrollAnchor(rowId: "user-7", offset: 3), for: "s-1", tab: "tab-b")
        let own = try #require(try place("s-1", tab: "tab-a", in: anchors))
        #expect((own["scrollAnchor"] as? [String: Any])?["rowId"] as? String == "user-42")
        #expect((own["scrollAnchor"] as? [String: Any])?["offset"] as? Double == 120.5)
        let other = try #require(try place("s-1", tab: "tab-b", in: anchors))
        #expect((other["scrollAnchor"] as? [String: Any])?["rowId"] as? String == "user-7")
        // A chat with no place kept says so: the page opens it at its latest message without asking.
        let none = try #require(try place("s-2", tab: "tab-a", in: anchors))
        #expect(none.isEmpty)
        // No store (a test host, the gallery) and no chat (a New Tab page): no place, and the page asks.
        #expect(try place("s-1", tab: "tab-a", in: nil) == nil)
        #expect(try place(nil, tab: "tab-a", in: anchors) == nil)
    }

    /// The reply to a fresh page's `ready` reads that place from the app's store, for the page's
    /// chat and the pane's tab: the same place `chat.scrollAnchor.get` answers there. A reconnect's
    /// page keeps its own place and gets none.
    @Test func theReadyReplyCarriesThePlaceAndAReconnectDoesNot() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchors-ready-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            AgentPaneScrollAnchors.shared = nil
            try? FileManager.default.removeItem(at: directory)
        }
        let anchors = AgentPaneScrollAnchors(directory: directory, files: AgentPaneStateFiles())
        anchors.remember(AgentPaneScrollAnchor(rowId: "user-7", offset: 3), for: "s-1", tab: "tab-b")
        /// The reply's value for chat s-1 in tab-b. `shared` is one global, another suite sets it
        /// (`ChatScrollRestoreTests`) and a reply suspends: a reply read while the store was not
        /// this test's is asked again.
        func value(_ request: AgentPaneRequest) async throws -> [String: Any] {
            for _ in 0 ..< 50 {
                AgentPaneScrollAnchors.shared = anchors
                let model = AgentPaneModel(host: PlaceHost(), sessionId: "s-1")
                model.tabKey = { "tab-b" }
                let reply = await AgentPaneHandshakeReply.reply(to: request, in: model)
                if AgentPaneScrollAnchors.shared === anchors { return try #require(Self.value(reply) as? [String: Any]) }
            }
            throw CancellationError()
        }
        let place = try #require(try await value(.ready)["place"] as? [String: Any])
        #expect((place["scrollAnchor"] as? [String: Any])?["rowId"] as? String == "user-7")
        AgentPaneScrollAnchors.shared = anchors
        let asked = Self.value(AgentPaneScrollAnchors.reply(to: "chat.scrollAnchor.get", params: ["sessionId": "s-1"], tab: "tab-b")) as? [String: Any]
        #expect(asked?["rowId"] as? String == "user-7")
        #expect(try await value(.reconnect)["place"] == nil)
    }

    /// Both hosts read and write the one store, so a chat opened on either reopens where the other
    /// left it — a pane with `agent.pageHost` on beside one without, or the setting changed between
    /// two runs.
    @Test func thePageHostAndThePanesOwnHostShareTheOneStore() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchors-shared-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = AgentPaneStateFiles()
        defer {
            AgentPaneScrollAnchors.shared = nil
            try? FileManager.default.removeItem(at: directory)
        }
        AgentPaneScrollAnchors.shared = AgentPaneScrollAnchors(directory: directory, files: files)

        // Written on the pane's own host, read on the page host.
        _ = Self.value(Self.call("chat.scrollAnchor", ["sessionId": "s-3", "rowId": "user-7", "offset": 8]))
        let provider = AgentPageProvider { _ in nil }
        let read = try await provider.call(
            AgentPageOps.namespace + "chat.scrollAnchor.get",
            params: .object(["sessionId": .string("s-3")]),
            context: PageCallContext(page: PageDescriptor.agent.id))
        #expect(read == .object(["rowId": .string("user-7"), "offset": .number(8)]))

        // And the other way: written on the page host, read on the pane's own.
        _ = try await provider.call(
            AgentPageOps.namespace + "chat.scrollAnchor",
            params: .object(["sessionId": .string("s-4"), "rowId": .string("user-9"), "offset": .number(3)]),
            context: PageCallContext(page: PageDescriptor.agent.id))
        let back = Self.value(Self.call("chat.scrollAnchor.get", ["sessionId": "s-4"])) as? [String: Any]
        #expect(back?["rowId"] as? String == "user-9")
    }

    @Test func aRequestWithoutAChatIsRefusedAndNothingIsKept() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchors-refuse-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = AgentPaneStateFiles()
        defer {
            AgentPaneScrollAnchors.shared = nil
            try? FileManager.default.removeItem(at: directory)
        }
        AgentPaneScrollAnchors.shared = AgentPaneScrollAnchors(directory: directory, files: files)
        #expect(Self.call("chat.scrollAnchor.get", [:])["ok"] as? Bool == false)
        #expect(Self.call("chat.scrollAnchor", ["sessionId": ""])["ok"] as? Bool == false)
        #expect(Self.call("chat.scrollAnchor.forget", ["sessionId": "s-5"])["ok"] as? Bool == false)
        // Refused, and nothing written under any of those chats.
        #expect(AgentPaneScrollAnchors.shared?.anchor(for: "s-5") == nil)
        #expect(AgentPaneScrollAnchors.shared?.anchor(for: "") == nil)
    }

    /// The routing, not only the answer. ``AgentPaneModel`` has no case for either op, so the pane's
    /// own host has to send them to this seam; take that out of ``AgentPaneBridge`` and a chat
    /// stops keeping its place again, which is the bug.
    ///
    /// A `WKScriptMessage` cannot be made outside WebKit, so this drives the seam the handler
    /// calls — `AgentPaneBridge.chatPlaceReply(for:)`, which takes the same `message.body` — and
    /// not the handler itself. That leaves the one call site uncovered by this test, so
    /// ``theHandlerStillCallsThatSeam`` reads it out of the source instead.
    @Test func thePanesOwnHostRoutesTheseOpsHereBecauseTheModelHasNoneForThem() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "anchors-route-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let files = AgentPaneStateFiles()
        defer {
            AgentPaneScrollAnchors.shared = nil
            try? FileManager.default.removeItem(at: directory)
        }
        AgentPaneScrollAnchors.shared = AgentPaneScrollAnchors(directory: directory, files: files)

        // What the host does with a page message, body and all: it writes, and it reads back.
        let wrote = try #require(AgentPaneBridge.chatPlaceReply(
            for: ["method": "chat.scrollAnchor",
                  "params": ["sessionId": "s-6", "rowId": "user-3", "offset": 9.0]] as [String: Any]))
        #expect(wrote["ok"] as? Bool == true)
        let read = try #require(AgentPaneBridge.chatPlaceReply(
            for: ["method": "chat.scrollAnchor.get", "params": ["sessionId": "s-6"]] as [String: Any]))
        #expect((read["value"] as? [String: Any])?["rowId"] as? String == "user-3")

        // Anything else is the model's: the host passes it on rather than answering it here.
        // `chat.unsentDraft` is a real op `AgentPaneRequest` decodes, so this says what it means to:
        // an op the model owns passes through, rather than merely that an unknown name does.
        #expect(AgentPaneBridge.chatPlaceReply(for: ["method": "chat.unsentDraft", "params": ["sessionId": "s-6"]] as [String: Any]) == nil)
        #expect(AgentPaneBridge.chatPlaceReply(for: ["method": "chat.scrollAnchor.forget"]) == nil)
        #expect(AgentPaneBridge.chatPlaceReply(for: "not a message") == nil)

        // And the model really has no route of its own, so the branch above is not dead code.
        for method in ["chat.scrollAnchor", "chat.scrollAnchor.get"] {
            let request = AgentPaneRequest(body: ["method": method, "params": ["sessionId": "s-6"]] as [String: Any])
            guard case .unsupported(let named) = request else {
                Issue.record("\(method) now decodes to \(request), so the host should stop intercepting it")
                continue
            }
            #expect(named == method)
        }
    }

    /// The one line the test above cannot reach: `WKScriptMessage` has no public initializer, so
    /// no test can send the handler a message, and every other test here calls the seam directly.
    /// Delete the handler's branch and all of them stay green while a chat silently stops keeping
    /// its place — the bug this suite exists for. So the call site is read out of the source.
    ///
    /// Renaming either symbol is fine; this test then names what to rewrite it to.
    @Test func theHandlerStillCallsThatSeam() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0 ..< 6 { root.deleteLastPathComponent() }
        let bridge = root.appending(path: "Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneBridge.swift")
        // Read, not guessed: a missing or unreadable file fails rather than passing vacuously.
        let source = try String(contentsOf: bridge, encoding: .utf8)
        guard let handler = source.range(of: "func userContentController(") else {
            Issue.record("AgentPaneBridge no longer has a userContentController handler")
            return
        }
        // Inside the handler, not merely somewhere in the file: the next doc comment ends the slice,
        // which today is the one on `reply(for:)`. Delete that doc comment and the slice widens to
        // the rest of the file, so this would stop proving *where* the call is — it would still
        // fail on the regression it exists for, since `chatPlaceReply` appears nowhere else here.
        let rest = source[handler.lowerBound...]
        let body = rest.range(of: "\n    /// ").map { String(rest[..<$0.lowerBound]) } ?? String(rest)
        #expect(body.contains("chatPlaceReply"),
                """
                AgentPaneBridge.userContentController no longer calls chatPlaceReply, so the page's \
                chat.scrollAnchor and chat.scrollAnchor.get reach AgentPaneModel, which has no case \
                for them: a chat stops reopening where the reader left it. Route them again, or \
                give AgentPaneModel the two ops and update this test.
                """)
    }
}
