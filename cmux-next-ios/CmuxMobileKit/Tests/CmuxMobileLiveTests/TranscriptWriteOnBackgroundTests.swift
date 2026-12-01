import CmuxConversationCore
import CmuxMobileAgentChat
@testable import CmuxMobileLive
import Foundation
import Testing

// The first cache miss part 5 found (Leo, 2026-11-30: "it doesnt load the necessary recent stuff
// nor serve properly cached stuff fast enough"). A chat's writes wait `writeDelay` (1 s in the app)
// for more records. The app left the screen with a reply that had just landed, iOS suspended or
// killed it before the timer fired, and the next open's head file lacked that turn.
// `AgentTranscriptCache.writeSoon` (called from `background()` under `writeOnBackgroundKey`)
// writes it at once. A second cache on the same folder stands in for the relaunched process.
// Duress: 50 chats streaming when the app backgrounds.

@MainActor @Suite struct TranscriptWriteOnBackgroundTests {
    private func turn(_ seq: Int, _ text: String) -> [JSONValue] {
        [
            #"{"seq":\#(seq),"dir":"mux","kind":"user_message","msg":{"text":"\#(text)","turnId":"t\#(seq)"}}"#,
            #"{"seq":\#(seq + 1),"dir":"agent","kind":"agent_message","msg":{"text":"reply \#(text)","turnId":"t\#(seq)"}}"#,
        ].map { try! JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
    }

    /// Saves `chats` chats with a newest turn, "backgrounds" (writeSoon or nothing), drains the
    /// queue as a suspension would leave it, and counts how many a relaunch's first frame finds
    /// with the newest turn.
    private func relaunchFindsNewest(writeOnBackground: Bool, chats: Int) -> Int {
        let directory = FileManager.default.temporaryDirectory.appending(path: "bg-write-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // A delay no test outlives: the timer never fires before the "kill".
        let cache = AgentTranscriptCache(directory: directory, writeDelay: .seconds(3600))
        for chat in 0..<chats {
            cache.save("acct|mac|tab\(chat)", sessionID: "s\(chat)", earlier: false, records: turn(1, "old") + turn(3, "new"))
        }
        if writeOnBackground { cache.writeSoon() }
        cache.drain()
        let relaunched = AgentTranscriptCache(directory: directory)
        return (0..<chats).filter { chat in
            relaunched.firstScreen("acct|mac|tab\(chat)")?.lastSeq == 4
        }.count
    }

    @Test func withoutTheFlagTheNewestTurnIsLost() {
        #expect(relaunchFindsNewest(writeOnBackground: false, chats: 1) == 0)
    }

    @Test func writeSoonKeepsTheNewestTurn() {
        #expect(relaunchFindsNewest(writeOnBackground: true, chats: 1) == 1)
    }

    @Test func duressFiftyStreamingChats() {
        #expect(relaunchFindsNewest(writeOnBackground: false, chats: 50) == 0)
        #expect(relaunchFindsNewest(writeOnBackground: true, chats: 50) == 50)
    }

    @Test func flagIsOffByDefault() {
        #expect(UserDefaults.standard.object(forKey: AgentTranscriptCache.writeOnBackgroundKey) == nil
            || UserDefaults.standard.bool(forKey: AgentTranscriptCache.writeOnBackgroundKey) == false)
    }
}
