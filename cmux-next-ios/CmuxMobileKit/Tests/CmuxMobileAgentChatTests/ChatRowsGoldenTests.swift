#if os(iOS)
@testable import CmuxMobileAgentChat
import Foundation
import Testing
import UIKit

/// An agent chat's transcript list shows the rows it showed before the source seam (#47189):
/// the same row ids, read from the list at the base (`golden`). This file compiles at the base.
@MainActor
@Suite struct ChatRowsGoldenTests {
    static let at = SmoothChatTests.at

    /// Three finished turns (one with an edit), a failed one, then a running turn.
    static func chat() -> AgentChatStore {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        var events = SmoothChatTests.turn(0) + SmoothChatTests.turn(1, edit: true) + SmoothChatTests.turn(2)
        events += [
            .userMessage(text: "try the fix", promptId: "p3", turnId: "t3", attachments: [], at: at),
            .turnStarted(turnId: "t3", at: at),
            .update(.agentThoughtChunk(text: "Checking the retry path.")),
            .update(.toolCall(ACPToolCall(id: "c3a", title: "bun test", kind: .execute, status: .completed,
                                          rawInput: .object(["command": .string("bun test")])))),
            .turnResult(turnId: "t3", status: .failed, errorText: "exit 1", at: at),
            .userMessage(text: "again", promptId: "p4", turnId: "t4", attachments: [], at: at),
            .turnStarted(turnId: "t4", at: at),
            .update(.toolCall(ACPToolCall(id: "c4a", title: "Read a.swift", kind: .read, status: .completed))),
            .update(.agentMessageChunk(text: "Still running", messageId: "m4")),
        ]
        store.apply(.batch(events))
        return store
    }

    /// The list in a window, as a reader sees it: off one, PagedList applies its first update and
    /// holds every later one until the list is back on screen (`PagedListController.update`), so a
    /// list read off screen after a reload shows the rows it had. Keep the window until the reads end.
    static func onScreen(_ list: ChatTranscriptList) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        host.view.addSubview(list.collectionView)
        list.collectionView.frame = host.view.bounds
        list.boundsMayHaveChanged()
        list.collectionView.layoutIfNeeded()
        return window
    }

    static func shown(_ list: ChatTranscriptList) -> [String] {
        list.collectionView.frame = CGRect(x: 0, y: 0, width: 390, height: 800)
        list.boundsMayHaveChanged()
        list.collectionView.layoutIfNeeded()
        return list.layout.items.map(\.id)
    }

    /// FNV-1a: stable across runs (Swift's `hashValue` is seeded per process).
    static func fnv(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 { hash = (hash ^ UInt64(byte)) &* 0x100_0000_01b3 }
        return String(hash, radix: 16)
    }

    /// Each row the list shows: its id, its kind and a hash of what it holds (its text, a tool's name
    /// and state, its gap) and of the text it draws that depends on time (a tool's or a group's
    /// duration), compared exactly. Left out of the first part only:
    /// the store stamps a tool call's start and end with the time it applied the record, and a
    /// thought gets a random id, both of which differ per run (the store has no clock seam).
    static func rows(_ list: ChatTranscriptList) -> String {
        shown(list).map { id in
            guard let row = list.row(id) else { return "\(id)|missing" }
            let held = withoutRunValues(String(reflecting: row.kind)) + " gap \(row.gap)"
            // A thought's id is random per run: its row id says "uuid" in its place.
            return "\(withoutRunValues(id))|\(row.hostedReuseKey)|\(fnv(held + " drawn " + drawnTimes(row.kind)))"
        }.joined(separator: ";")
    }

    /// The time-dependent text a row draws: a tool's or a group's duration.
    static func drawnTimes(_ kind: ChatRow.Kind) -> String {
        let wording = ToolWording()
        func time(_ calls: [ACPToolCall]) -> String {
            guard let start = calls.compactMap(\.startedAt).min(), let end = calls.compactMap(\.endedAt).max(),
                  let seconds = wording.shown(end.timeIntervalSince(start)) else { return "-" }
            return wording.duration(seconds)
        }
        switch kind {
        case .tool(let call): return time([call])
        case .toolGroup(let calls, _): return time(calls)
        default: return ""
        }
    }

    /// The description with every date (`2026-11-22 10:13:51 +0000`) replaced by "fixture" when it
    /// is the fixture's time, else "now", and every UUID by "uuid".
    static func withoutRunValues(_ text: String) -> String {
        let fixture = String(describing: at)
        let date = #/\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2} \+\d{4}/#
        let uuid = #/[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/#
        return text.replacing(date) { String($0.output) == fixture ? "fixture" : "now" }.replacing(uuid, with: "uuid")
    }

    /// The chat as it opens: finished, edited, failed and running turns.
    @Test func anAgentChatShowsTheRowsItShowedBefore() {
        let shown = Self.rows(ChatTranscriptList(store: Self.chat(), surface: AgentChatSurface()))
        #expect(shown == Self.golden["open"], "CMUX_CHAT_ROWS open=\(shown)")
    }

    /// A chat opened on its newest page: older history waits above (the session line says so).
    @Test func aChatWithOlderHistoryShowsTheRowsItShowedBefore() {
        let store = Self.chat()
        store.apply(.earlierHistory(true))
        let shown = Self.rows(ChatTranscriptList(store: store, surface: AgentChatSurface()))
        #expect(shown == Self.golden["older"], "CMUX_CHAT_ROWS older=\(shown)")
    }

    /// A chat past its window, the reader resting on its end: the oldest turns go to disk.
    @Test func aWindowedChatShowsTheRowsItShowedBefore() {
        let store = AgentChatStore(source: SmoothChatTests.Silent())
        store.nextFrame = nil
        store.apply(.batch((0..<(AgentChatStore.windowTrigger + 6)).flatMap { SmoothChatTests.turn($0) }))
        let list = ChatTranscriptList(store: store, surface: AgentChatSurface())
        let window = Self.onScreen(list)
        defer { window.isHidden = true }
        _ = Self.shown(list)
        list.spillIfResting()
        list.reload()
        let shown = Self.rows(list)
        #expect(shown == Self.golden["window"], "CMUX_CHAT_ROWS window=\(store.turns.count) turns \(shown)")
    }

    /// Read from the list by these same tests at the base, before the source seam: this file on
    /// the 11-22 tree without #47189's list changes, on a simulator. This tree folds no finished
    /// turn's work under "Worked for", so a finished turn's edit, thought and tool rows are rows of
    /// their own (a thought's random id reads "uuid"); an actions row hashes its whole turn as this
    /// tree's `AgentTurn` holds it. The `window` chat (turns with no work to fold) reads as it did
    /// at feat-cmux-next 0ddeae6e apart from those actions rows.
    static let golden: [String: String] = [
        "open": [
            "session-start|other|1c4218c70a24b51c",
            "u-t0|prompt|2589998d5cba70f2",
            "m-m0#0|block|e0c2e2ee9e1210f9",
            "m-m0#1|block|c644c18a4eec627a",
            "m-m0#2|block|3e4d31ed93a7cddf",
            "a-t0|actions|2c40de3b091e6b7a",
            "u-t1|prompt|a39645d0faae190",
            "m-m1#0|block|fdce16b5b0a09c17",
            "m-m1#1|block|a729456754b4ac01",
            "m-m1#2|block|2a80a48cdb204d7b",
            "e-c1|edit|dabafd77786ea175",
            "a-t1|actions|2a41f28352166525",
            "u-t2|prompt|13af67ce73347557",
            "m-m2#0|block|6ff6902577470b91",
            "m-m2#1|block|1d8ed7a94ae0859c",
            "m-m2#2|block|1c3ed6bfe689c82f",
            "a-t2|actions|e7bd6006878a4a32",
            "u-t3|prompt|f5319198ea837374",
            "t-uuid|thought|5e36d51df2569806",
            "c-c3a|tool|d52c467a58243bab",
            "x-t3|failed|85237c66ad111166",
            "u-t4|prompt|ef5c62eedfb47df7",
            "c-c4a|tool|2a0b043869026af4",
            "m-m4#0|block|bd9fa6d3cde9daca",
        ].joined(separator: ";"),
        "older": [
            "session-start|other|56f8aebb3b0318ab",
            "u-t0|prompt|2589998d5cba70f2",
            "m-m0#0|block|e0c2e2ee9e1210f9",
            "m-m0#1|block|c644c18a4eec627a",
            "m-m0#2|block|3e4d31ed93a7cddf",
            "a-t0|actions|2c40de3b091e6b7a",
            "u-t1|prompt|a39645d0faae190",
            "m-m1#0|block|fdce16b5b0a09c17",
            "m-m1#1|block|a729456754b4ac01",
            "m-m1#2|block|2a80a48cdb204d7b",
            "e-c1|edit|dabafd77786ea175",
            "a-t1|actions|2a41f28352166525",
            "u-t2|prompt|13af67ce73347557",
            "m-m2#0|block|6ff6902577470b91",
            "m-m2#1|block|1d8ed7a94ae0859c",
            "m-m2#2|block|1c3ed6bfe689c82f",
            "a-t2|actions|e7bd6006878a4a32",
            "u-t3|prompt|f5319198ea837374",
            "t-uuid|thought|5e36d51df2569806",
            "c-c3a|tool|d52c467a58243bab",
            "x-t3|failed|85237c66ad111166",
            "u-t4|prompt|ef5c62eedfb47df7",
            "c-c4a|tool|2a0b043869026af4",
            "m-m4#0|block|bd9fa6d3cde9daca",
        ].joined(separator: ";"),
        "window": [
            "session-start|other|56f8aebb3b0318ab",
            "u-t46|prompt|f1cee86c7724c33c",
            "m-m46#0|block|f06e3f769fd2a021",
            "m-m46#1|block|736172b894fc7f72",
            "m-m46#2|block|1a5e8fef9ad8ec7f",
            "a-t46|actions|cfcd9a59c270cabc",
            "u-t47|prompt|899f6bfc0d6fb016",
            "m-m47#0|block|8d671b577b16321",
            "m-m47#1|block|3c710c676d994119",
            "m-m47#2|block|af07ebca3c84f0e5",
            "a-t47|actions|efd9a032a82b575e",
            "u-t48|prompt|4f58eff8457d7475",
            "m-m48#0|block|c773a235b5590009",
            "m-m48#1|block|d6eb47c5070cf3c8",
            "m-m48#2|block|935362b368e5b717",
            "a-t48|actions|5961761dbb39f3c",
            "u-t49|prompt|15fd357bdf6ff038",
            "m-m49#0|block|eeb50e7af58dd129",
            "m-m49#1|block|e0dc5828439ac04f",
            "m-m49#2|block|1522358cb7699639",
            "a-t49|actions|2bd61da69fc5b4ca",
            "u-t50|prompt|7f53abe41a2b5426",
            "m-m50#0|block|3a33270db1e5d179",
            "m-m50#1|block|8f46a2e97f6c33c5",
            "m-m50#2|block|f3ef6dfb43b03349",
            "a-t50|actions|d10389594c375c32",
            "u-t51|prompt|833ae978e2e58963",
            "m-m51#0|block|1038634c7c35f9d",
            "m-m51#1|block|fd9de4198b26801e",
            "m-m51#2|block|9853aba2d7b90ceb",
            "a-t51|actions|259d78317c970c10",
            "u-t52|prompt|a555065dbad7aec",
            "m-m52#0|block|24c862b5700d3e55",
            "m-m52#1|block|68bd4e694287c37",
            "m-m52#2|block|dc7b250e9a2f9d39",
            "a-t52|actions|5e7063af593ba0a",
            "u-t53|prompt|a3ace543bead5e9",
            "m-m53#0|block|e2559b11d0d3afe9",
            "m-m53#1|block|c6239e5eb4886af0",
            "m-m53#2|block|48afce9bee5ee927",
            "a-t53|actions|ed9775206c61083c",
            "u-t54|prompt|a80cb2980cbe799a",
            "m-m54#0|block|6c4c149cfc13f401",
            "m-m54#1|block|50bc3dc82ae7309",
            "m-m54#2|block|3e21cf1cefe56931",
            "a-t54|actions|8fc60bb041eba20a",
            "u-t55|prompt|87a22b05f672ba27",
            "m-m55#0|block|ce109261e1bdf4d",
            "m-m55#1|block|abebd90289457022",
            "m-m55#2|block|334adc2a7c4598c3",
            "a-t55|actions|4e6d7c05939f7a80",
            "u-t56|prompt|3a07eb21b1721be0",
            "m-m56#0|block|149b5dfbb5bbbdd5",
            "m-m56#1|block|c4a738bb943fa52b",
            "m-m56#2|block|4e06e9c8e66ffe91",
            "a-t56|actions|2956f825d9a99592",
            "u-t57|prompt|c04b297c9ab623bd",
            "m-m57#0|block|223076f597101a1",
            "m-m57#1|block|f2bd85b44d5c4604",
            "m-m57#2|block|e7886eef9a98477",
            "a-t57|actions|c40324e7aacb094",
            "u-t58|prompt|7d07283d6e9a334e",
            "m-m58#0|block|7a7eae1769ab819",
            "m-m58#1|block|75df5b0ce2feedad",
            "m-m58#2|block|de2fffd5b61e0289",
            "a-t58|actions|89ee54ad9c7f00d2",
            "u-t59|prompt|22cedb48f61d0d6b",
            "m-m59#0|block|af13f2a7dd4eb5cd",
            "m-m59#1|block|136b260d78c7ee26",
            "m-m59#2|block|1f0c613dca39f32b",
            "a-t59|actions|bd29b645825d0550",
            "u-t60|prompt|d3d15cf2280eb58b",
            "m-m60#0|block|14606a540574ef09",
            "m-m60#1|block|526bb5e47a727b46",
            "m-m60#2|block|f17e192cb376948f",
            "a-t60|actions|9aca3d98e8f86800",
            "u-t61|prompt|1e73233143f1c86e",
            "m-m61#0|block|609eb25a3f3ac9dd",
            "m-m61#1|block|d947cf50cf4ff0cd",
            "m-m61#2|block|e250978c041c3089",
            "a-t61|actions|3c9447d16a008036",
            "u-t62|prompt|bffc454cc7702231",
            "m-m62#0|block|cae4eb909a251089",
            "m-m62#1|block|6496efbe2be02618",
            "m-m62#2|block|678b4f5ce71d5f37",
            "a-t62|actions|56511dd03aee3458",
            "u-t63|prompt|c473a46736905274",
            "m-m63#0|block|c2ff53d19ed7b4e5",
            "m-m63#1|block|1a6dd14fb27179df",
            "m-m63#2|block|c5540278b5c02ce5",
            "a-t63|actions|6c6b30cdd0d0d21a",
            "u-t64|prompt|2647195019a520f",
            "m-m64#0|block|732f663cf44c6311",
            "m-m64#1|block|b20dc01c598a8c8a",
            "m-m64#2|block|a9ade1df3b76a09f",
            "a-t64|actions|aa59c89cf4b16ff8",
            "u-t65|prompt|a2856343cd39e702",
            "m-m65#0|block|916c8bdd2537e86d",
            "m-m65#1|block|69b03c29a3eaefd1",
            "m-m65#2|block|feb6ec70722b64d1",
            "a-t65|actions|ca6c6345d32b9c3e",
            "u-t66|prompt|af3f63330e0cdbe5",
            "m-m66#0|block|20ebb7129c8826e1",
            "m-m66#1|block|94bcd0b5137366c",
            "m-m66#2|block|9adf7366af322ea7",
            "a-t66|actions|a7f08ecc865f3020",
            "u-t67|prompt|366f9f6519063da8",
            "m-m67#0|block|5ea2c436323bdbc5",
            "m-m67#1|block|2c68dba16694f1d3",
            "m-m67#2|block|aec50531982931f5",
            "a-t67|actions|7c3456f95a1a94aa",
            "u-t68|prompt|9a8619d1989c3083",
            "m-m68#0|block|a752f70b8d57ef19",
            "m-m68#1|block|349505d5b225923e",
            "m-m68#2|block|d2b6d65b8f3ae41f",
            "a-t68|actions|92fca0fe74a7aeb0",
            "u-t69|prompt|c02f8f3c8e2ea246",
            "m-m69#0|block|1afd7820ad1e8bd",
            "m-m69#1|block|cf753c2fdd9fe5",
            "m-m69#2|block|13c451221e74199",
            "a-t69|actions|801a7681f2939d96",
            "u-t70|prompt|e8ad35601196a1c4",
            "m-m70#0|block|e3189c3f33f77c59",
            "m-m70#1|block|1d99e65d00819903",
            "m-m70#2|block|5c2685a08a7719b5",
            "a-t70|actions|d6caca37ab30bf52",
            "u-t71|prompt|7711c695ba2d3541",
            "m-m71#0|block|cc152a47a94eeb61",
            "m-m71#1|block|a98b1cc7ba40fbdc",
            "m-m71#2|block|75a9b309bf73fd6f",
            "a-t71|actions|14f3c8c62aec3038",
            "u-t72|prompt|4f93a39fb3f75d7e",
            "m-m72#0|block|81d48d4b182b8d8d",
            "m-m72#1|block|feddd21700433541",
            "m-m72#2|block|f2e14d8522c32f45",
            "a-t72|actions|15f6b20db9c0651a",
            "u-t73|prompt|7b449318a81e051b",
            "m-m73#0|block|89d2d9d1437057fd",
            "m-m73#1|block|dee252e706e8ccba",
            "m-m73#2|block|e8bbd5a20f7719bb",
            "a-t73|actions|816ba82bd15ddec4",
            "u-t74|prompt|2aa9bf126b886f8",
            "m-m74#0|block|debb77ffe21b4fb9",
            "m-m74#1|block|6ef517fef3fcbe8f",
            "m-m74#2|block|fa23e44baf55309d",
            "a-t74|actions|a9639c029d5fe5da",
            "u-t75|prompt|aedb888c48d43c35",
            "m-m75#0|block|beecfea474eaa881",
            "m-m75#1|block|d76da76db2304008",
            "m-m75#2|block|47ec51ea2d336517",
            "a-t75|actions|45051aaa93afc0c8",
            "u-t76|prompt|a32316cbcbbdd612",
            "m-m76#0|block|2df567be78266c25",
            "m-m76#1|block|b1c529ff1a42783d",
            "m-m76#2|block|1d3ee1ad77a93f5d",
            "a-t76|actions|fd466a80e716e822",
            "u-t77|prompt|6ef2de7c32d5ef1f",
            "m-m77#0|block|d679200d5911d855",
            "m-m77#1|block|f82188a38d6d3036",
            "m-m77#2|block|efe5597b8c0fa16b",
            "a-t77|actions|a1e14dc2a227035c",
            "u-t78|prompt|260d798d04a74c5c",
            "m-m78#0|block|831381dcdc9d8e29",
            "m-m78#1|block|212472ad5080e2bb",
            "m-m78#2|block|6540037230e728d5",
            "a-t78|actions|8927db604e3cd5e2",
            "u-t79|prompt|4e14aff7b011bb59",
            "m-m79#0|block|eadc5fef5bf7dc21",
            "m-m79#1|block|ab7ede1445f6f254",
            "m-m79#2|block|1bccbe22682ccaff",
            "a-t79|actions|c7fa8f8d757d8de8",
            "u-t80|prompt|83da6d9d3695bdc1",
            "m-m80#0|block|21e071ab53b304a1",
            "m-m80#1|block|c4206995cfe29784",
            "m-m80#2|block|30786318d820a007",
            "a-t80|actions|555c10f31e8863dc",
            "u-t81|prompt|f575dc678dff2a44",
            "m-m81#0|block|cbabf0f168443e89",
            "m-m81#1|block|960a1c9d16c5f6ab",
            "m-m81#2|block|8bd175348005e401",
            "a-t81|actions|48a93458128b9652",
            "u-t82|prompt|880d3a2024868d9b",
            "m-m82#0|block|a15480a9f7fa7271",
            "m-m82#1|block|7d4ebce40bcbc1a2",
            "m-m82#2|block|4dea6cf9b63040ef",
            "a-t82|actions|d6fa5069bbf78e84",
            "u-t83|prompt|5c5c4aa7305fe5fe",
            "m-m83#0|block|34389efab03fe5a1",
            "m-m83#1|block|d66ea7be0534c489",
            "m-m83#2|block|4dcb4e9243fb3ed",
            "a-t83|actions|7b9d3e1a8cc84076",
            "u-t84|prompt|bba42f93c53cc4b5",
            "m-m84#0|block|a9ec5d66f7293bf9",
            "m-m84#1|block|97868240370ebc70",
            "m-m84#2|block|2c20104d937a83b7",
            "a-t84|actions|96c9d875fcffe8f4",
            "u-t85|prompt|f7342f8a3210f78",
            "m-m85#0|block|1ad60e2da7fbafa1",
            "m-m85#1|block|d7eeb8c816aecdb7",
            "m-m85#2|block|e721c60660c7d839",
            "a-t85|actions|f9a055e3b20ff96a",
            "u-t86|prompt|7bbb8583af3e779f",
            "m-m86#0|block|a3670ac256a3a199",
            "m-m86#1|block|cf00c7fb0dacd19e",
            "m-m86#2|block|511fb58e2e234dbf",
            "a-t86|actions|b68ceff2338423cc",
            "u-t87|prompt|afebbdd348265e92",
            "m-m87#0|block|f55c96a2a6eefaa9",
            "m-m87#1|block|60a986cb01f28545",
            "m-m87#2|block|eab1031d5a21b48d",
            "a-t87|actions|ad0cc0ba9ee51276",
            "u-t88|prompt|5add56ff2c7a43d9",
            "m-m88#0|block|af6c18b97b491501",
            "m-m88#1|block|59e854133501c2cc",
            "m-m88#2|block|e745407a68c0e087",
            "a-t88|actions|1b3e99c46d5e539c",
            "u-t89|prompt|32d62094810fd4dc",
            "m-m89#0|block|54b99c822f10e959",
            "m-m89#1|block|b6b6b9f7417a3fb3",
            "m-m89#2|block|ac6137b476820201",
            "a-t89|actions|9682a8f91c4e5242",
            "u-t90|prompt|9168e6959e6f164a",
            "m-m90#0|block|24cbbab3b1c56c1",
            "m-m90#1|block|6e5fb00c28acd939",
            "m-m90#2|block|e7d258e950717691",
            "a-t90|actions|25ecdb8055a98b0a",
            "u-t91|prompt|e30c0c8d82c88b57",
            "m-m91#0|block|11ed5180a9372375",
            "m-m91#1|block|f5dab7582cdf6892",
            "m-m91#2|block|c2a89c6c3caf9f8b",
            "a-t91|actions|72e1943e399a29a0",
            "u-t92|prompt|d996091c1f3ef790",
            "m-m92#0|block|f7de8de1542beb75",
            "m-m92#1|block|f5f21cad4d88171b",
            "m-m92#2|block|6a5a53ffba1e8381",
            "a-t92|actions|659e51e9574a8dc2",
            "u-t93|prompt|a74acce72ffc13ad",
            "m-m93#0|block|6dfed6eed2cc41e1",
            "m-m93#1|block|b094204b17bbd3b4",
            "m-m93#2|block|cbf154bea9d51327",
            "a-t93|actions|5e73ace253b4dc9c",
            "u-t94|prompt|9668130389d83896",
            "m-m94#0|block|d8a674a06087b1c9",
            "m-m94#1|block|b4f5b17a1498a8b5",
            "m-m94#2|block|d100e73e97afef39",
            "a-t94|actions|899141207f493a22",
            "u-t95|prompt|5f16ddf7e5fb9193",
            "m-m95#0|block|7d98c552d961eaa5",
            "m-m95#1|block|6253d4140675268e",
            "m-m95#2|block|21fd55a8904f45c3",
            "a-t95|actions|5463fb6205e3a130",
            "u-t96|prompt|7e6553a5d07ac1c",
            "m-m96#0|block|18f756e481710c55",
            "m-m96#1|block|60d7f4cbed95fe27",
            "m-m96#2|block|8e4d2b4ecdb3a8f9",
            "a-t96|actions|d4855cbbccd3e60a",
            "u-t97|prompt|7186c267abbada19",
            "m-m97#0|block|bdf4eb325906f739",
            "m-m97#1|block|c76ec49f2f17cea0",
            "m-m97#2|block|ce2032210ce68357",
            "a-t97|actions|a54a48873bbff9f4",
            "u-t98|prompt|51008556173416d2",
            "m-m98#0|block|679c59c775c57701",
            "m-m98#1|block|3aaa7721f264a121",
            "m-m98#2|block|16b4ee7e614047b1",
            "a-t98|actions|5ff67621a954872a",
            "u-t99|prompt|6dc46aa52774b8df",
            "m-m99#0|block|1e33572844040f25",
            "m-m99#1|block|e048c09315338d9a",
            "m-m99#2|block|36cd731ed04a973b",
            "a-t99|actions|37baa351aeaec3e0",
            "u-t100|prompt|20b310283621d248",
            "m-m100#0|block|136e11983802c99f",
            "m-m100#1|block|359a5f8799c48c61",
            "m-m100#2|block|659c56282df56b83",
            "a-t100|actions|a4beedcfbea385ae",
            "u-t101|prompt|da31e1ce493fe505",
            "m-m101#0|block|282b3434f17e2249",
            "m-m101#1|block|776cd059c4ab5cda",
            "m-m101#2|block|8421e988d014328f",
            "a-t101|actions|42dc265dafd99a2",
            "u-t102|prompt|8f4a88d156665522",
            "m-m102#0|block|23d6cbea677292b3",
            "m-m102#1|block|9494645618784ea3",
            "m-m102#2|block|e17ad37222fe9e9b",
            "a-t102|actions|d7d366864e5f61de",
            "u-t103|prompt|3abf1e3b060bcaf",
            "m-m103#0|block|7b5624b66ee48131",
            "m-m103#1|block|d07bad49cc76b47c",
            "m-m103#2|block|20fcae3a7e75704f",
            "a-t103|actions|ff3f6b45ac317ea",
            "u-t104|prompt|aff24c68bfd27c14",
            "m-m104#0|block|682bdd847b6b45f",
            "m-m104#1|block|6f25eeafa5fec7dd",
            "m-m104#2|block|13e2f1a9f9b9c1d3",
            "a-t104|actions|77a4b8e368f9731e",
            "u-t105|prompt|8e7f99a6206732d1",
            "m-m105#0|block|3f679c0cff3218c9",
            "m-m105#1|block|bee1a4404befd456",
            "m-m105#2|block|4b89e879d3fd2277",
            "a-t105|actions|1b13c212ee23c5fa",
            "u-t106|prompt|c4a8b52ce80cd90e",
            "m-m106#0|block|2594529d6b4271bb",
            "m-m106#1|block|60a74c8791a447af",
            "m-m106#2|block|38b795729e363b3b",
            "a-t106|actions|16ad00ada67d6a8e",
            "u-t107|prompt|e677f302a16202b",
            "m-m107#0|block|545d7df21e5242a1",
            "m-m107#1|block|41959646a2fd0fa8",
            "m-m107#2|block|b00c97280f1cc3d7",
            "a-t107|actions|ade1fbd2336b07f2",
            "u-t108|prompt|e0b074d2c61a7aa0",
            "m-m108#0|block|aae517aba8a5a21f",
            "m-m108#1|block|e34756ec53797179",
            "m-m108#2|block|5be31b855552aab3",
            "a-t108|actions|147426cdcd8cb7e",
            "u-t109|prompt|43fe345488e57f7d",
            "m-m109#0|block|cda94b23ea4ef3c9",
            "m-m109#1|block|eae7f294ee37d7d2",
            "m-m109#2|block|3bf56624210394ef",
            "a-t109|actions|9640cc378b3f38c2",
            "u-t110|prompt|44d23d6f70eb9c1f",
            "m-m110#0|block|c7c46a68a26d7a71",
            "m-m110#1|block|d019750da2e1cc0c",
            "m-m110#2|block|58010972ae38736f",
            "a-t110|actions|ef8c1ca7a3249292",
            "u-t111|prompt|790275bf09d38312",
            "m-m111#0|block|fb0f4ad3124e0353",
            "m-m111#1|block|30c9fe0bb101c2f3",
            "m-m111#2|block|d9bd01f65fd3b027",
            "a-t111|actions|66bdc7c5121cf91a",
            "u-t112|prompt|84bae77f86e9e935",
            "m-m112#0|block|1b1de063d9a3a255",
            "m-m112#1|block|42e5b8989c76a6aa",
            "m-m112#2|block|8c143aa915f5563",
            "a-t112|actions|58f0049aee3aca6",
            "u-t113|prompt|d889fae464ce33f8",
            "m-m113#0|block|760a48717bde4d63",
            "m-m113#1|block|9920d3a9a517aff1",
            "m-m113#2|block|3a3316c08c729883",
            "a-t113|actions|a0db2f0ef192e9ee",
            "u-t114|prompt|5123f20be633b21b",
            "m-m114#0|block|9a001778029ebd61",
            "m-m114#1|block|ce2a7b58b01b8eb8",
            "m-m114#2|block|3e1e2eab6aa1a8b7",
            "a-t114|actions|87fa01479ddbdaf2",
            "u-t115|prompt|25730292f20d0a7e",
            "m-m115#0|block|cc79e2472ddaef1b",
            "m-m115#1|block|620856a7d5da587f",
            "m-m115#2|block|9d87daaae160607f",
            "a-t115|actions|54d4ec130bc2ed52",
            "u-t116|prompt|4cf12588f842e241",
            "m-m116#0|block|bde4c4ad2b91a47d",
            "m-m116#1|block|4d75d0f1ab0032e6",
            "m-m116#2|block|d1c873f4f72b48b3",
            "a-t116|actions|793bc4b4609d4fde",
            "u-t117|prompt|be8c94534fac4ec4",
            "m-m117#0|block|13802b1fd222696b",
            "m-m117#1|block|2f7744347c1c526d",
            "m-m117#2|block|edfd6f40261581d3",
            "a-t117|actions|34453dd2d518f2de",
            "u-t118|prompt|ded31d931e6d7597",
            "m-m118#0|block|6a4d8e3e25e76b61",
            "m-m118#1|block|b849eb0f69d0a1c4",
            "m-m118#2|block|7d9f59831320c58f",
            "a-t118|actions|606a364e40b2f132",
            "u-t119|prompt|9344f21dbff8da8a",
            "m-m119#0|block|a06a81548a0b4443",
            "m-m119#1|block|3cf898404d38eeb",
            "m-m119#2|block|85613ecb4912a6d7",
            "a-t119|actions|98c9beb88565a7a",
            "u-t120|prompt|6014a06de31fdb6a",
            "m-m120#0|block|4a65b246af5d97f7",
            "m-m120#1|block|32b4e3769b70b60f",
            "m-m120#2|block|f50210b8542543c7",
            "a-t120|actions|713cd7de2eb4caf6",
            "u-t121|prompt|f3e7b40544a3fdf7",
            "m-m121#0|block|e92bee6b7cd73be9",
            "m-m121#1|block|9b2d72e559a43788",
            "m-m121#2|block|bd3299a039d62617",
            "a-t121|actions|4f0d641cb5af5f36",
            "u-t122|prompt|5ffd741b3e749830",
            "m-m122#0|block|bad0fb654ca0d483",
            "m-m122#1|block|7584f576c1b66fbd",
            "m-m122#2|block|ecd5dbc0829e1e2f",
            "a-t122|actions|18224785d6788b56",
            "u-t123|prompt|f20dde6097a55d4d",
            "m-m123#0|block|70019e7014180dc9",
            "m-m123#1|block|bbe1541b34e127b6",
            "m-m123#2|block|2cde8e51ce1caf1f",
            "a-t123|actions|d2c9c30e81a75a66",
            "u-t124|prompt|69006c24dce2aeb6",
            "m-m124#0|block|fd273da969e8f6cf",
            "m-m124#1|block|e159b1d4a7f59083",
            "m-m124#2|block|a5afcb6d613eee27",
            "a-t124|actions|3040e492af9ac5a6",
            "u-t125|prompt|211ca4ed00e06292",
            "m-m125#0|block|2937436c17050071",
            "m-m125#1|block|6d4ae83f61b4f35c",
            "m-m125#2|block|c20885d68b2e4fe7",
            "a-t125|actions|9b9b9e4c46e1dce1",
        ].joined(separator: ";"),
    ]
}
#endif
