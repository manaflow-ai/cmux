#if os(iOS)
import CmuxConversationCore
@testable import CmuxMobileChief
import CmuxMobileFeed
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Lawrence, 2026-12: Chief's messages came in only once the app was in front, because a parked link
/// was brought back by the app becoming active and by nothing else. A background wake
/// (``LiveCoordinator/refreshChief(within:)``) now reads them: before `foreground()` the message is in
/// the open conversation and on disk, and the link rests again.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2))) struct ChiefRefreshInBackgroundTests {
    /// The Mac's Chief: its conversation, and the events that reach the phone with its next reply.
    final class MacChief: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [[String: Any]] = []
        private var events: [Data] = []
        private var asked: [String] = []
        private var subscribed = false
        var commands: [String] { lock.withLock { asked } }

        init(texts: [String]) { for text in texts { say(text, announced: false) } }

        func say(_ text: String, announced: Bool = true) {
            lock.withLock {
                let seq = messages.count + 1
                let message: [String: Any] = [
                    "id": "msg_\(seq)", "conversation": "conv_chief", "seq": seq, "client_msg_id": "c\(seq)", "author": "agent_mux",
                    "parts": [["type": "text", "text": text]], "created_at": "2026-12-20T09:41:07.000Z", "reactions": [],
                ]
                messages.append(message)
                // As the daemon: only a subscribed connection hears of it.
                if announced, subscribed {
                    events.append(line(["event": "conversation-changed", "conversation": "conv_chief", "rev": seq,
                                        "transaction": NSNull(), "change": ["kind": "message", "message": message]]))
                }
            }
        }

        func answer(_ data: Data) -> [Data] {
            data.split(separator: 0x0A).flatMap { request -> [Data] in
                guard let object = try? JSONSerialization.jsonObject(with: Data(request)) as? [String: Any],
                      let id = object["id"] as? String, let cmd = object["cmd"] as? String else { return [] }
                return lock.withLock {
                    asked.append(cmd)
                    if cmd == "subscribe" { subscribed = true }
                    let summary: [String: Any] = [
                        "id": "conv_chief", "owner": "local", "title": "Chief", "rev": messages.count, "last_seq": messages.count,
                        "participants": [["id": "user_local", "kind": "human", "display_name": "You"],
                                         ["id": "agent_mux", "kind": "agent", "display_name": "Chief", "agent_class": "mux"]],
                        "read_cursors": [:], "created_at": "2026-12-20T09:00:00.000Z", "updated_at": "2026-12-20T09:00:00.000Z",
                    ]
                    let reply: [String: Any] = switch cmd {
                    case "conversation-list": ["conversations": [summary]]
                    case "conversation-snapshot": ["conversation": summary, "messages": Array(messages.suffix(object["tail"] as? Int ?? 50))]
                    case "conversation-history":
                        ["messages": messages.filter { ($0["seq"] as? Int ?? 0) < (object["before_seq"] as? Int ?? .max) }]
                    default: [:]
                    }
                    let answer = [line(["id": id, "ok": true, "data": reply])]
                    // Behind a page, which only the conversation's channel asks for: Home's list has
                    // a channel of its own and shows no messages. A new connection's page has them
                    // already (`rev`).
                    guard cmd == "conversation-snapshot" || cmd == "conversation-history" else { return answer }
                    defer { events = [] }
                    return answer + events
                }
            }
        }

        private func line(_ object: [String: Any]) -> Data {
            ((try? JSONSerialization.data(withJSONObject: object)) ?? Data()) + Data([0x0A])
        }
    }

    private let stays = ChiefStaysOnItsMacTests()
    /// This test's own Chief and history: other suites' links put the app's one on their Macs.
    private let history = ConversationTranscriptCache(directory: FileManager.default.temporaryDirectory.appending(path: "chief-refresh-\(UUID().uuidString)"))
    private let phone: ChiefSession

    init() {
        phone = ChiefSession(backend: ChiefOfflineBackend(), transcripts: history)
        phone.useTranscriptAccount("me")
        phone.historySync = ChiefHistorySync()
    }

    /// A linked phone with Chief open on `mine`, then in the background.
    private func away(_ chief: MacChief) async -> (LiveCoordinator, AppStore, ChiefCountingDialer) {
        let store = AppStore(teams: [], activeTeamID: "", workspaces: [], feed: [], tabMemory: .inMemory())
        let dialer = ChiefCountingDialer { mac, data in mac == "mine" ? chief.answer(data) : [] }
        let live = stays.coordinator(store: store, dialer: dialer, chief: phone)
        live.showing(macIDs: nil)
        await stays.settle { live.chiefIsServed && phone.store.hasLoadedNewest && texts == ["Morning."] }
        live.background()
        return (live, store, dialer)
    }

    private func finish(_ live: LiveCoordinator) {
        live.stop()
        history.removeAll()
    }

    private var texts: [String] { phone.store.messages.map(\.text) }

    /// `away`: a short time keeps the link and probes it, a long one dials beside it.
    @Test(arguments: [Duration.seconds(5), .seconds(600)])
    func aWakeReadsWhatChiefSaidAndParksTheLink(after away: Duration) async throws {
        let chief = MacChief(texts: ["Morning."])
        let (live, _, _) = await self.away(chief)
        defer { finish(live) }
        #expect(texts == ["Morning."])
        live.parkedAt["mine"] = live.instants.now() - away
        for index in 1...30 { chief.say("Update \(index)") }

        let result = await live.refreshChief(within: .seconds(20))
        let mine = live.sessions["mine"]
        #expect(result == .current(news: true), """
        asked \(chief.commands), phase \(String(describing: mine?.link.phase)), served \(mine?.servedLink != nil), \
        chiefLive \(live.chiefLive), connected \(phone.isConnected), backend \(type(of: phone.backend))
        """)
        // Before the app is opened:
        #expect(live.isBackgrounded)
        #expect(texts.last == "Update 30")
        #expect(texts.count == 31)
        #expect(await history.syncedRange("mac:mine")?.newestSeq == 31, "a launch after a kill reads it from disk")
        #expect(live.sessions["mine"]?.link.isBackgrounded == true, "its link rests again")
        #expect(live.sessions["other"]?.link.isBackgrounded == true, "the other Mac's never moved")
        #expect(live.parkedAt["mine"] != nil)
        #expect(!chief.commands.contains("conversation-op"), "reading in the background marks nothing read")

        // A second wake with nothing new says so.
        #expect(await live.refreshChief(within: .seconds(20)) == .current(news: false))
    }

    /// The Mac's agents never answer here (the dialer has none): Chief comes up all the same, well
    /// before that wait ends (20 s), so a wake has time left to read.
    @Test func chiefDoesNotWaitForTheMacsAgents() async throws {
        let chief = MacChief(texts: ["Morning."])
        let started = ContinuousClock.now
        let (live, _, _) = await away(chief)
        defer { finish(live) }
        #expect(ContinuousClock.now - started < .seconds(15))
        #expect(live.sessions["mine"]?.acpmux.isReady == false)
    }

    /// Reading one Mac's Chief says nothing about another's: what its notifications showed waits for it.
    @Test func readingOneMacKeepsWhatAnotherMacsNotificationsShowed() async throws {
        let chief = MacChief(texts: ["Morning."])
        let (live, _, _) = await away(chief)
        defer { finish(live) }
        func shown(_ mac: String) -> [ConversationMessage] {
            [ConversationMessage(id: "push:\(mac)", seq: nil, clientMessageID: nil, senderID: "agent_mux", sentAt: Date(), text: "From \(mac)")]
        }
        phone.notifiedMessages = ["mine": shown("mine"), "other": shown("other")]
        defer { phone.notifiedMessages = [:] }
        chief.say("While away")
        #expect(await live.refreshChief(within: .seconds(20)) == .current(news: true))
        let shows = await live.waitUntil(within: .seconds(10), { texts.last == "While away" })
        #expect(shows, "shows \(texts), asked \(chief.commands), known \(phone.newestKnownSeq)")
        #expect(phone.notifiedMessages.keys.sorted() == ["other"])
    }

    @Test func aMacThatIsNotReachedEndsTheWakeInItsBudget() async throws {
        let chief = MacChief(texts: ["Morning."])
        let (live, _, dialer) = await away(chief)
        defer { finish(live) }
        dialer.setDown("mine", true)
        let mine = try #require(live.sessions["mine"])
        mine.link.send(.linkDropped(generation: mine.link.dialGeneration, reason: "dropped"))
        #expect(await live.refreshChief(within: .milliseconds(500)) == .unreachable)
        #expect(mine.link.isBackgrounded)
        let chiefSession = phone
        // An offline store reads what the phone kept from disk.
        _ = await live.waitUntil(within: .seconds(10), { texts == ["Morning."] })
        let onDisk = await history.syncedRange("mac:mine")
        #expect(texts == ["Morning."], """
        the kept conversation stays: backend \(type(of: chiefSession.backend)), mac \(chiefSession.macID ?? "none"), \
        target \(chiefSession.chiefTarget ?? "none"), kept \(chiefSession.store.isShowingKeptTranscript), loaded \(chiefSession.store.hasLoadedNewest), \
        phase \(mine.link.phase), on disk \(String(describing: onDisk))
        """)
    }

    /// The person opens the app during the wake: the link it brought back is theirs, not parked.
    @Test func openingTheAppDuringTheWakeKeepsTheLink() async throws {
        let chief = MacChief(texts: ["Morning."])
        let (live, _, _) = await away(chief)
        defer { finish(live) }
        live.parkedAt["mine"] = live.instants.now() - .seconds(600)
        chief.say("While away")
        let wake = Task { await live.refreshChief(within: .seconds(20)) }
        await Task.yield()
        live.willEnterForeground()
        _ = await wake.value
        #expect(!live.isBackgrounded)
        #expect(live.sessions["mine"]?.link.isBackgrounded == false)
        _ = await live.waitUntil(within: .seconds(10), { texts.last == "While away" })
        #expect(texts.last == "While away")
    }

    /// The links come back as the app returns, once: `.active` right after it starts nothing again.
    @Test func theReturnStartsBeforeTheAppIsActiveAndOnlyOnce() async throws {
        let chief = MacChief(texts: ["Morning."])
        let (live, _, _) = await away(chief)
        defer { finish(live) }
        live.willEnterForeground()
        #expect(!live.isBackgrounded)
        #expect(live.sessions["mine"]?.link.isBackgrounded == false)
        let generation = live.sessions["mine"]?.link.dialGeneration
        live.foreground()
        #expect(live.sessions["mine"]?.link.dialGeneration == generation)
    }
}
#endif
