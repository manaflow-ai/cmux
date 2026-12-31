import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Duress numbers for keeping sends while offline (always on, no setting), on the real
/// `AcpmuxSessionSource` hold and a real `HeldSendStore` on disk, against a fake Mac. Each cell runs with it off (before, a test-only switch) and on (after) and prints one
/// `KEEPSENDS_DURESS` line; the expectations hold the after column. Leo, 2026-12-01: "you can
/// just type and you can just send, and that can eventually just be like caught and, you know,
/// queued up".
@MainActor
@Suite(.serialized) struct KeepSendsOfflineDuressTests {
    /// A fake acpmux that answers the first `answers` prompts and leaves the rest unanswered
    /// (a Mac that stops mid-drain), keeping every prompt it got.
    final class Mac: @unchecked Sendable {
        private let lock = NSLock()
        private var _prompts: [(text: String, promptID: String, resend: Bool)] = []
        let answers: Int
        init(answers: Int = .max) { self.answers = answers }
        var prompts: [(text: String, promptID: String, resend: Bool)] { lock.withLock { _prompts } }
        /// True when this prompt is answered.
        func prompted(_ text: String, _ id: String, _ resend: Bool) -> Bool {
            lock.withLock {
                _prompts.append((text, id, resend))
                return _prompts.count <= answers
            }
        }
    }

    nonisolated static func link(_ mac: Mac) -> MockMacLink {
        MockMacLink { _, data in
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return [] }
            let id = object["id"].map { "\($0)" } ?? "null"
            func reply(_ result: String) -> Data { Data(#"{"jsonrpc":"2.0","id":\#(id),"result":\#(result)}"#.utf8) }
            switch method {
            case "initialize":
                return [reply(#"{"protocolVersion":1,"_meta":{"acpmux":{"fullAccess":true}}}"#)]
            case "_acpmux/watch":
                return [reply(#"{"sessions":[{"sessionId":"s1","name":"lane","harness":"claude","cwd":"/tmp/w","status":"running"}]}"#)]
            case "_acpmux/attach":
                return [reply(#"{"session":{"sessionId":"s1","status":"running","pending":[]},"hasMore":false,"lastSeq":0,"events":[]}"#)]
            case "session/prompt":
                let params = object["params"] as? [String: Any]
                let text = ((params?["prompt"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
                let meta = (params?["_meta"] as? [String: Any])?["acpmux"] as? [String: Any]
                let answered = mac.prompted(text, meta?["promptId"] as? String ?? "", meta?["resend"] as? Bool ?? false)
                return answered ? [reply(#"{"stopReason":"end_turn"}"#)] : []
            default:
                return [reply("{}")]
            }
        }
    }

    struct Chat {
        let hub: AcpmuxHub
        let link: MockMacLink
        let source: AcpmuxSessionSource
        let store: AgentChatStore
    }

    /// The chat opened with keeping sends `on` (its sends kept in `folder`), the link up or not.
    func open(_ mac: Mac, on: Bool, folder: URL, online: Bool) async throws -> Chat {
        let link = Self.link(mac)
        let hub = AcpmuxHub()
        hub.keepsSendsOffline = { on }
        hub.heldSendsDirectory = folder
        if online { await hub.bind(try await link.openChannel(service: "acpmux", args: [:])) }
        let source = hub.source(sessionID: "s1", summary: KeepSendsOfflineTests.summary)
        let store = AgentChatStore(source: source)
        for _ in 0..<200 { await Task.yield() }
        return Chat(hub: hub, link: link, source: source, store: store)
    }

    func settle(_ until: () -> Bool) async {
        for _ in 0..<5000 where !until() { await Task.yield() }
    }

    func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("keep-sends-duress-\(UUID().uuidString)", isDirectory: true)
    }

    static func ms(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    static func report(_ cell: String, _ setting: Bool, _ fields: String) {
        let line = "KEEPSENDS_DURESS cell=\(cell) setting=\(setting ? "on" : "off") \(fields)"
        print(line)
        // The fleet's simulator run keeps attachments (its console log is not always there).
        Attachment.record(line, named: "keepsends-duress-\(cell)-\(setting ? "on" : "off").txt")
    }

    /// 50 sends while the Mac is out of reach for six hold windows, then the link comes back.
    @Test func fiftySendsThroughSixWindowsOffline() async throws {
        for on in [false, true] {
            let mac = Mac()
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let chat = try await open(mac, on: on, folder: dir, online: false)
            defer { withExtendedLifetime(chat.hub) {} }
            // The window shortened to 50 ms and the Mac out of reach for 300 ms: six windows, as a
            // minute is of the real 10 s one; the real window again before the link is back.
            chat.source.heldPromptWindow = .milliseconds(50)
            for index in 0..<50 { chat.store.send(prompt: "send \(index)") }
            await settle { chat.source.heldPrompts.count == 50 }
            try await Task.sleep(for: .milliseconds(300)) // test: six of the shortened windows
            for _ in 0..<500 { await Task.yield() }
            let back = 50 - chat.source.heldPrompts.count
            chat.source.heldPromptWindow = .seconds(10)
            let reconnect = ContinuousClock.now
            await chat.hub.bind(try await chat.link.openChannel(service: "acpmux", args: [:]))
            await settle { mac.prompts.count == 50 }
            let drained = Self.ms(ContinuousClock.now - reconnect)
            for _ in 0..<500 { await Task.yield() }
            let texts = mac.prompts.map(\.text)
            let inOrder = texts == (0..<50).map { "send \($0)" }
            let duplicates = texts.count - Set(mac.prompts.map(\.promptID)).count
            var kept = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: dir))
            Self.report("offline-6-windows-50-sends", on,
                        "on_mac=\(texts.count) back_in_composer=\(back) in_order=\(inOrder) duplicates=\(duplicates) "
                            + "drain_ms=\(on ? String(format: "%.1f", drained) : "-") left_on_disk=\(kept.load().count)")
            if on {
                #expect(inOrder && duplicates == 0 && back == 0)
                #expect(kept.load().isEmpty)
            } else {
                #expect(back == 50 && texts.isEmpty)
            }
        }
    }

    /// An app kill at every point of a 30-send queue: after k sends tapped offline (k = 0...30),
    /// and mid-drain after the Mac answered j of 30 (j = 0...30). The next run opens the chat
    /// online; acpmux runs a `promptId` once, so a resend of one it got is not a loss.
    @Test func appKilledAtEveryPointOfAThirtySendQueue() async throws {
        for on in [false, true] {
            var lost = 0, outOfOrder = 0, points = 0, resent = 0, killedAfterTaps = 0
            for (kind, cut) in (0...30).map({ ("tapped", $0) }) + (0...30).map({ ("answered", $0) }) {
                let dir = folder()
                defer { try? FileManager.default.removeItem(at: dir) }
                let first = Mac(answers: kind == "answered" ? cut : 0)
                var ids: [String] = []
                do {
                    let chat = try await open(first, on: on, folder: dir, online: kind == "answered")
                    let sends = kind == "tapped" ? cut : 30
                    for index in 0..<sends { chat.store.send(prompt: "send \(index)") }
                    if kind == "tapped" {
                        await settle { chat.source.heldPrompts.count == sends }
                    } else {
                        await settle { first.prompts.count == 30 }
                    }
                    for _ in 0..<200 { await Task.yield() }
                    ids = (0..<sends).map { "send \($0)" }
                    killedAfterTaps += sends
                    withExtendedLifetime(chat) {} // the app is killed here: nothing more of this run
                }
                let second = Mac()
                let next = try await open(second, on: on, folder: dir, online: true)
                await settle { second.prompts.count >= ids.count - min(ids.count, kind == "answered" ? cut : 0) }
                for _ in 0..<500 { await Task.yield() }
                let got = first.prompts.prefix(kind == "answered" ? cut : 0).map(\.text) + second.prompts.map(\.text)
                let unique = got.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
                lost += ids.filter { !unique.contains($0) }.count
                if unique != ids.filter({ unique.contains($0) }) { outOfOrder += 1 }
                resent += second.prompts.filter(\.resend).count
                points += 1
                withExtendedLifetime(next) {}
            }
            Self.report("app-killed-30-send-queue", on,
                        "kill_points=\(points) sends_lost=\(lost) of=\(killedAfterTaps) points_out_of_order=\(outOfOrder) resends=\(resent)")
            if on { #expect(lost == 0 && outOfOrder == 0) }
        }
    }

    /// What a Send costs the main thread (the synchronous `send`, with the disk write) with
    /// 0...500 sends already held offline.
    @Test func mainThreadCostPerSendWithFiveHundredHeld() async throws {
        for on in [false, true] {
            let mac = Mac()
            let dir = folder()
            defer { try? FileManager.default.removeItem(at: dir) }
            let chat = try await open(mac, on: on, folder: dir, online: false)
            defer { withExtendedLifetime(chat.hub) {} }
            chat.source.heldPromptWindow = .seconds(3600)
            let text = String(repeating: "a typical message of a few words ", count: 6)
            var all: [Double] = [], last100: [Double] = []
            for index in 0..<500 {
                let id = UUID().uuidString
                let clock = ContinuousClock.now
                chat.source.send(.prompt(text: "\(index) \(text)", attachments: [], steer: false, promptID: id, resend: false))
                let spent = Self.ms(ContinuousClock.now - clock)
                all.append(spent)
                if index >= 400 { last100.append(spent) }
                if index % 50 == 0 { for _ in 0..<50 { await Task.yield() } }
            }
            await settle { chat.source.heldPrompts.count == 500 }
            let file = try #require(HeldSendStore(accountID: "acct-1", macID: "mac-1", sessionID: "s1", directory: dir)).url
            let bytes = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int) ?? 0
            Self.report("main-thread-per-send-500-held", on,
                        String(format: "p50_ms=%.3f p95_ms=%.3f p50_ms_at_400_500_held=%.3f p95_ms_at_400_500_held=%.3f file_bytes=%d",
                               Self.percentile(all, 0.5), Self.percentile(all, 0.95),
                               Self.percentile(last100, 0.5), Self.percentile(last100, 0.95), bytes))
        }
    }
}
