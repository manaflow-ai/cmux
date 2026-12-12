// DEBUG and Demo builds only: the gallery's fixtures are never compiled into Production.
#if DEBUG && os(iOS)
import Foundation

/// Transcript accuracy: records acpmux writes that change rows already drawn (a queued prompt taken
/// back, a steer withdrawn, a message a harness retry replaced, acpmux's own next attempt at a cut
/// turn). Each is built from the raw records, mapped as a live chat maps them
/// (``AgentChatGalleryRoot/recordMapper``), and each `-before` scenario stops just before the record
/// that changes the rows, so the pair shows the change.
extension AgentChatGalleryFixtures {
    static var accuracy: [AgentChatGalleryScenario] {
        let g = "Record accuracy"
        var seq = 0
        func record(_ minute: Double, _ dir: String, _ kind: String, _ msg: [String: JSONValue]) -> JSONValue {
            seq += 1
            return .object(["sessionId": .string("gallery"), "seq": .number(Double(seq)),
                            "at": .number(at(minute).timeIntervalSince1970 * 1000), "dir": .string(dir),
                            "kind": .string(kind), "msg": .object(msg)])
        }
        func mux(_ minute: Double, _ kind: String, _ msg: [String: JSONValue]) -> JSONValue { record(minute, "mux", kind, msg) }
        func prompt(_ turn: String, _ text: String, at minute: Double = 0, _ extra: [String: JSONValue] = [:]) -> [JSONValue] {
            let msg: [String: JSONValue] = ["turnId": .string(turn), "promptId": .string("p-\(turn)"), "text": .string(text)]
            return [mux(minute, "user_message", msg.merging(extra) { $1 }),
                    mux(minute, "turn_started", ["turnId": .string(turn)])]
        }
        func say(_ text: String, _ id: String, at minute: Double = 0.2) -> JSONValue {
            return record(minute, "in", "agent_message_chunk", ["method": .string("session/update"), "params": .object([
                "sessionId": .string("gallery"),
                "update": .object(["sessionUpdate": .string("agent_message_chunk"), "messageId": .string(id),
                                   "content": .object(["type": .string("text"), "text": .string(text)])]),
            ])])
        }
        func end(_ turn: String, _ status: String = "completed", at minute: Double = 1, _ extra: [String: JSONValue] = [:]) -> JSONValue {
            let msg: [String: JSONValue] = ["turnId": .string(turn), "status": .string(status)]
            return mux(minute, "turn_result", msg.merging(extra) { $1 })
        }
        // `-before` stops just before the record that changes the rows; the scenario itself opens on
        // the same rows and then plays the change live, record by record, so a recording shows the
        // rows change as a live chat changes them.
        func pair(_ id: String, _ title: String, harness: GalleryHarness = .claude, status: AgentSessionSummary.Status = .idle,
                  running: String? = nil, before: [JSONValue], change: [JSONValue], after: [JSONValue] = []) -> [AgentChatGalleryScenario] {
            let live: [GalleryStep] = [.wait(2500)] + (change + after).flatMap { [GalleryStep.record($0), .wait(900)] }
            return [.init(id: "\(id)-before", group: g, title: "\(title): before", harness: harness, status: status,
                          records: before, runningTurn: running),
                    .init(id: id, group: g, title: title, harness: harness, status: status,
                          records: before, live: live, liveDelay: 0, runningTurn: running)]
        }

        // A queued prompt taken back (`queue_removed`) and a guest's prompt the owner declined
        // (`queue_declined`, then its `queue_removed`): only the prompt still waiting stays.
        seq = 0
        let queueBefore = prompt("t1", "Fix the reconnect delay.")
            + [say("Reading the dialer before changing anything.", "t1-m"),
               mux(0.3, "queued", ["promptId": .string("q1"), "text": .string("Also check the relay fallback."), "position": .number(0)]),
               mux(0.4, "queued", ["promptId": .string("q2"), "text": .string("Then run the link tests."), "position": .number(1)]),
               mux(0.5, "queued", ["promptId": .string("q3"), "text": .string("Rename the dialer while you're there."), "position": .number(2)])]
        let queueChange = [mux(0.6, "queue_removed", ["promptId": .string("q1"), "turnId": .string("tq1"), "queued": .number(2)]),
                           mux(0.7, "queue_declined", ["promptId": .string("q3"), "turnId": .string("tq3")]),
                           mux(0.7, "queue_removed", ["promptId": .string("q3"), "turnId": .string("tq3"), "reason": .string("declined")])]
        let queue = pair("accuracy-queue-removed", "Queued prompts removed and declined (one stays)", status: .running, running: "t1",
                         before: queueBefore, change: queueChange)

        // A steer taken back before the agent read it (`steer_withdrawn`): its bubble goes, the other stays.
        // The newest is the one taken back: a sent message sits at the top of the screen, so its row
        // going is in the frame.
        seq = 0
        let steerBefore = prompt("t1", "Fix the reconnect delay.")
            + [say("Reading the dialer before changing anything.", "t1-m"),
               mux(0.3, "user_message", ["turnId": .string("t1"), "promptId": .string("s1"), "steer": .bool(true),
                                         "text": .string("Also keep the terminal's scroll position.")]),
               mux(0.4, "user_message", ["turnId": .string("t1"), "promptId": .string("s2"), "steer": .bool(true),
                                         "text": .string("Start the backoff at 250 ms.")])]
        let steer = pair("accuracy-steer-withdrawn", "A steer withdrawn before the agent read it (the other stays)",
                         status: .running, running: "t1", before: steerBefore,
                         change: [mux(0.5, "steer_withdrawn", ["promptId": .string("s2"), "turnId": .string("t1")])])

        // Codex retried its model request mid-message (`message_superseded`): the abandoned partial
        // goes, the redelivered message stays.
        seq = 0
        let supersededBefore = prompt("t1", "Why does the reconnect take so long?")
            + [say("The reconnect waits on the ICE ti", "m1")]
        let superseded = pair("accuracy-message-superseded", "A Codex message superseded by its retry", harness: .codex,
                              status: .running, running: "t1", before: supersededBefore,
                              change: [mux(0.4, "message_superseded", ["oldMessageId": .string("m1"), "newMessageId": .string("m2"),
                                                                     "reason": .string("harness_retry"), "source": .string("codex"),
                                                                     "turnId": .string("t1")])],
                              after: [say("The reconnect waits for the ICE timeout (5 s) ", "m2", at: 0.5),
                                      say("before it tries the relay. Lowering it to 1.5 s ", "m2", at: 0.55),
                                      say("brings the median reconnect from 6.2 s to 2.1 s.", "m2", at: 0.6),
                                      end("t1")])

        // acpmux's next attempt at a turn a connection error cut (`auto_resume`): it continues that
        // turn, and its instructions to the agent are never drawn as the person's message.
        let continuation = "Your previous turn was cut off by a connection error (stream disconnected before completion). "
            + "Check what already finished (files, commands, messages), then continue from where it stopped. "
            + "Do not redo work that completed."
        func attempt(_ turn: String, after cut: String, at minute: Double) -> [JSONValue] {
            prompt(turn, continuation, at: minute, [
                "promptId": .string("p-\(cut)~resume-1"),
                "_meta": .object(["provenance": .object(["kind": .string("auto_resume"), "promptId": .string("p-\(cut)"),
                                                         "attempt": .number(1), "turnId": .string(cut)])]),
            ]) + [say("The dialer waited 5 s on ICE before the relay; I lowered it to 1.5 s and the link tests pass.", "\(turn)-m", at: minute + 0.2),
                  end(turn, at: minute + 1)]
        }
        seq = 0
        let cutBefore = prompt("t1", "Fix the reconnect delay.")
            + [say("Reading the dialer before changing anything.", "t1-m"),
               end("t1", "failed", at: 0.5, ["errorText": .string("stream disconnected before completion"),
                                             "detail": .string("outcome_unknown")])]
        let resumed = pair("accuracy-auto-resume", "acpmux's next attempt continues the cut turn", before: cutBefore,
                           change: attempt("t1r", after: "t1", at: 2))
        // The page's edge: a long cut turn's prompt alone (the opener read), then the attempt, with
        // the cut turn's own end on the page before.
        seq = 0
        let opener = prompt("t1", "Fix the reconnect delay.") + attempt("t1r", after: "t1", at: 2)
        // The turn it continues is on an older page: its work shows, its instructions do not.
        seq = 0
        let alone = attempt("t1r", after: "t1", at: 2)
        return queue + steer + superseded + resumed + [
            .init(id: "accuracy-auto-resume-opener", group: g, title: "The attempt at a page's edge (the cut turn's prompt only)", records: opener),
            .init(id: "accuracy-auto-resume-alone", group: g, title: "The attempt, the turn it continues not loaded", records: alone),
        ]
    }
}
#endif
