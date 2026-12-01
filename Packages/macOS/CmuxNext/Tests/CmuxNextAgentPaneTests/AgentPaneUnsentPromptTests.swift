import Foundation
import Testing
import CmuxNextCompat
import CmuxNextDesign
@testable import CmuxNextAgentPane

/// A prompt the person sent that acpmux never acknowledged survives the app's end (a crash, a
/// quit, an update relaunch) and goes again exactly once afterwards, at the relay boundary: the
/// page's frames into ``AgentPaneTransport`` against a stand-in acpmux. A relaunch is a new
/// ``AgentPanePromptJournal`` on the same file and a new transport: nothing of the first run's
/// memory is left, as after a crash. The pane's own storage does not survive a relaunch, so the
/// host keeps the prompt; acpmux runs the resent prompt id at most once (`hub/turns.rs`, its
/// ledger and `logged_prompt`, covered by `a_resend_after_a_restart_is_answered_from_the_log`).
@Suite(.serialized)
@MainActor
struct AgentPaneUnsentPromptTests {
    static let daemon = "/tmp/cmux-unsent-prompt-test/acpmux.sock"

    nonisolated final class Clock: Sendable {
        private let value = Mutex(Date(timeIntervalSince1970: 2_000_000_000))
        var now: Date { value.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { value.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    static func journalURL() -> URL {
        FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("unsent-prompt-\(UUID().uuidString)").appendingPathComponent(AgentPanePromptJournal.fileName)
    }

    static func prompt(id: Int, promptId: String) -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"method":"session/prompt","params":{"sessionId":"s-1","prompt":[{"type":"text","text":"Fix the flaky test"}],"_meta":{"acpmux":{"promptId":"\#(promptId)"}}}}"#
    }

    nonisolated static func mux(_ frame: [String: Any]) -> [String: Any]? {
        (((frame["params"] as? [String: Any])?["_meta"] as? [String: Any])?["acpmux"]) as? [String: Any]
    }

    @Test func aLargePromptAndMoreThan64PendingPromptsSurviveTheJournal() throws {
        let url = Self.journalURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let journal = AgentPanePromptJournal(url: url)
        let owner = UUID()
        for index in 0..<65 {
            #expect(journal.record(.init(daemon: "daemon", sessionId: "s-1", promptId: "p-\(index)", params: "{}", at: Date()), owner: owner))
        }
        let large = String(repeating: "x", count: 9 * 1024 * 1024)
        #expect(journal.record(.init(daemon: "daemon", sessionId: "s-1", promptId: "large", params: large, at: Date()), owner: owner))
        #expect(journal.entries().count == 66)
        #expect(journal.entries().last?.params.utf8.count == 9 * 1024 * 1024)
        #expect(AgentPanePromptJournal(url: url).entries().count == 66)
    }
}
