import Foundation
import CmuxNextCompat
import CryptoKit
import Testing
@testable import CmuxNextAgentPane

/// cx-0q7o slice 2c, at the relay boundary (the page's frames into ``AgentPaneTransport``, out to
/// acpmux): a click on Allow takes a ticket for that prompt and option and the answer goes out,
/// on a local daemon (the acpmux WebSocket stand-in) and on another machine's (a remote wire).
/// There, with the machine's key bound to the asking run, the answer carries the person's
/// decision proof; without a ticket it carries none and the pane says approvals are off.
@Suite(.serialized)
@MainActor
struct AgentPaneRelayedAllowTests {
    static let nonce = String(repeating: "ab", count: 32)
    static let instance = String(repeating: "c", count: 32)

    /// What the page received, awaited as it arrives (never on a timer).
    final class PageInbox: @unchecked Sendable { // crash-allow: test support; every access holds the lock
        private let state = Mutex<(frames: [String], waiters: [(String, CheckedContinuation<String, Never>)])>(([], []))

        nonisolated func deliver(_ frames: [String]) {
            let ready = state.withLock { state -> [(CheckedContinuation<String, Never>, String)] in
                state.frames += frames
                var ready: [(CheckedContinuation<String, Never>, String)] = []
                state.waiters.removeAll { needle, waiter in
                    guard let frame = state.frames.first(where: { $0.contains(needle) }) else { return false }
                    ready.append((waiter, frame))
                    return true
                }
                return ready
            }
            for (waiter, frame) in ready { waiter.resume(returning: frame) }
        }

        /// The first frame that contains `needle`.
        func frame(containing needle: String) async -> String {
            await withCheckedContinuation { waiter in
                let found = state.withLock { state -> String? in
                    if let frame = state.frames.first(where: { $0.contains(needle) }) { return frame }
                    state.waiters.append((needle, waiter))
                    return nil
                }
                if let found { waiter.resume(returning: found) }
            }
        }
    }

    static func pending(instance: String = instance) -> String {
        #"{"jsonrpc":"2.0","method":"_acpmux/permission_pending","params":{"sessionId":"s","permissionId":"p1","decisionNonce":"\#(nonce)","personInstance":"\#(instance)","request":{"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}]}}}"#
    }

    static func allow(ticket: String?) -> String {
        let meta = ticket.map { #","_meta":{"cmuxGesture":"\#($0)"}"# } ?? ""
        return #"{"jsonrpc":"2.0","id":7,"method":"_acpmux/permission_respond","params":{"sessionId":"s","permissionId":"p1","optionId":"yes"\#(meta)}}"#
    }

    /// An unticketed Allow for `p9`, a prompt the page never read (this Mac holds no record of it).
    static func unrecordedAllow(id: Int) -> String {
        allow(ticket: nil).replacingOccurrences(of: #""id":7"#, with: "\"id\":\(id)")
            .replacingOccurrences(of: #""permissionId":"p1""#, with: #""permissionId":"p9""#)
    }

    static func intent(option: String, permission: String = "p1", answers: [String: Any]? = nil,
                       annotations: [String: Any]? = nil) -> AgentPaneGestureIntent? {
        var params: [String: Any] = ["sessionId": "s", "permissionId": permission, "optionId": option]
        params["answers"] = answers
        params["annotations"] = annotations
        return AgentPaneGestureIntent(gestureParams: ["intent": ["method": "_acpmux/permission_respond", "params": params]])
    }

    static func pendingQuestion() -> String {
        #"{"jsonrpc":"2.0","method":"_acpmux/permission_pending","params":{"sessionId":"s","permissionId":"p1","decisionNonce":"\#(nonce)","personInstance":"\#(instance)","request":{"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"no","kind":"reject_once"}],"toolCall":{"_meta":{"acpmux":{"question":{"items":[{"id":"q1","prompt":"Which one?"}]}}}}}}}"#
    }

    /// Codex review of #25424: the ticket binds the answers and annotations the person picked, by
    /// their canonical JSON, so a ticket taken for one answer never redeems (nor gets signed for)
    /// another, nested Codex answers and annotations included.
    @Test func aTicketIsForExactlyItsAnswersAndAnnotations() throws {
        let codexB: [String: Any] = ["q1": ["answers": ["B"]]]
        let notes: [String: Any] = ["Which one?": ["preview": "[ B ]", "notes": "n"]]
        let intent = try #require(Self.intent(option: "yes", answers: codexB, annotations: notes))
        func frame(_ answers: Any?, _ annotations: Any? = nil) -> [String: Any] {
            var params: [String: Any] = ["sessionId": "s", "permissionId": "p1", "optionId": "yes", "_meta": ["cmuxGesture": "t"]]
            params["answers"] = answers
            params["annotations"] = annotations
            return params
        }
        let method = "_acpmux/permission_respond"
        // Key order does not matter: the canonical JSON is the same.
        #expect(intent.matches(method: method, params: frame(["q1": ["answers": ["B"]]], ["Which one?": ["notes": "n", "preview": "[ B ]"]])))
        #expect(!intent.matches(method: method, params: frame(["q1": ["answers": ["A"]]], notes)))
        #expect(!intent.matches(method: method, params: frame(codexB, ["Which one?": ["preview": "[ B ]", "notes": "m"]])))
        #expect(!intent.matches(method: method, params: frame(codexB)))
        #expect(!intent.matches(method: method, params: frame(nil)))
        // Codex review, round 2: canonically equivalent Unicode is not the same answer (a
        // composed and a decomposed é can name two files on that machine), in answers and notes.
        let composed = try #require(Self.intent(option: "yes", answers: ["Path?": "/tmp/caf\u{E9}"],
                                                annotations: ["Path?": ["notes": "caf\u{E9}"]]))
        #expect(composed.matches(method: method, params: frame(["Path?": "/tmp/caf\u{E9}"], ["Path?": ["notes": "caf\u{E9}"]])))
        #expect(!composed.matches(method: method, params: frame(["Path?": "/tmp/cafe\u{301}"], ["Path?": ["notes": "caf\u{E9}"]])))
        #expect(!composed.matches(method: method, params: frame(["Path?": "/tmp/caf\u{E9}"], ["Path?": ["notes": "cafe\u{301}"]])))
        // A ticket without answers never redeems an answer that has some.
        let plain = try #require(Self.intent(option: "yes"))
        #expect(plain.matches(method: method, params: frame(nil)))
        #expect(!plain.matches(method: method, params: frame(codexB)))
        // Answers in an intent are objects; anything else breaks the contract.
        #expect(AgentPaneGestureIntent(gestureParams: ["intent": ["method": method, "params": [
            "sessionId": "s", "permissionId": "p1", "optionId": "yes", "answers": "B"]]]) == nil)
        #expect(AgentPaneGestureIntent(gestureParams: ["intent": ["method": "session/set_mode", "params": [
            "modeId": "m", "answers": ["q": "B"]]]]) == nil)
    }

    /// 2026-10-21: Leo answered a question card on another machine and acpmux refused it, "allowing
    /// a permission is accepted only from the cmux app". A second answer reserved before the first
    /// answer's frame went out revoked the first ticket (one slot per method), so the first answer
    /// went out unproved. Each ask keeps its own ticket, as each prompt does (#29745).
    @Test func answersToTwoAsksReservedBackToBackKeepTheirOwnTickets() throws {
        let clock = AgentPaneSlowStartPromptTests.Clock()
        let gestures = AgentPaneUserGestures(now: { clock.now })
        let firstIntent = try #require(Self.intent(option: "yes", permission: "p1"))
        let secondIntent = try #require(Self.intent(option: "yes", permission: "p2"))
        func frame(_ permission: String, option: String = "yes") -> [String: Any] {
            ["sessionId": "s", "permissionId": permission, "optionId": option, "_meta": ["cmuxGesture": "t"]]
        }
        let method = "_acpmux/permission_respond"

        // Two clicks, two asks, before either answer's frame reaches the relay.
        gestures.record(click: true)
        let first = try #require(gestures.reserve(connection: 1, intent: firstIntent))
        gestures.record(click: true)
        let second = try #require(gestures.reserve(connection: 1, intent: secondIntent))
        #expect(gestures.redeem(first, connection: 1, method: method, params: frame("p1")),
                "the second ask's answer revoked the first ask's ticket")
        #expect(gestures.redeem(second, connection: 1, method: method, params: frame("p2")))

        // A newer answer to the same ask still replaces the older one.
        gestures.record(click: true)
        let older = try #require(gestures.reserve(connection: 1, intent: firstIntent))
        gestures.record(click: true)
        let newerIntent = try #require(Self.intent(option: "no", permission: "p1"))
        let newer = try #require(gestures.reserve(connection: 1, intent: newerIntent))
        #expect(!gestures.redeem(older, connection: 1, method: method, params: frame("p1")))
        #expect(gestures.redeem(newer, connection: 1, method: method, params: frame("p1", option: "no")))

        // Answer tickets stay bounded per connection, the oldest going first.
        var reserved: [String] = []
        for index in 0..<(AgentPaneUserGestures.permissionTicketsKept + 2) {
            gestures.record(click: true)
            let intent = try #require(Self.intent(option: "yes", permission: "q\(index)"))
            reserved.append(try #require(gestures.reserve(connection: 1, intent: intent)))
        }
        #expect(!gestures.redeem(reserved[0], connection: 1, method: method, params: frame("q0")))
        #expect(!gestures.redeem(reserved[1], connection: 1, method: method, params: frame("q1")))
        #expect(gestures.redeem(reserved[2], connection: 1, method: method, params: frame("q2")))
        let last = reserved.count - 1
        #expect(gestures.redeem(reserved[last], connection: 1, method: method, params: frame("q\(last)")))
    }

    /// A prompt of a peer of this Mac's daemon (a chat opened with `--host`): another daemon run
    /// than the one this connection talks to, on the local WebSocket.
    static func peerPending() -> String {
        #"{"jsonrpc":"2.0","method":"_acpmux/permission_pending","params":{"sessionId":"s","permissionId":"p1","decisionNonce":"\#(nonce)","personInstance":"\#(instance)","peer":"far","via":"peer","request":{"toolCall":{"toolCallId":"call-1","kind":"execute"},"options":[{"optionId":"yes","kind":"allow_once"},{"optionId":"always","kind":"allow_always"},{"optionId":"no","kind":"reject_once"}]}}}"#
    }

    /// The relay id of the newest `method` frame the stand-in got.
    static func relayID(_ server: AcpmuxStandInServer, _ method: String, after count: Int) async throws -> Int {
        #expect(await server.wait { ($0.first?.frames.filter { $0.contains(method) }.count ?? 0) > count })
        let sent = try #require(server.peers.first?.frames.last { $0.contains(method) })
        return try #require((try JSONSerialization.jsonObject(with: Data(sent.utf8)) as? [String: Any])?["id"] as? Int)
    }

    static func refusal(_ id: Int, peer: String) -> String {
        #"{"jsonrpc":"2.0","id":\#(id),"error":{"code":-32000,"message":"approve this on the Mac app","data":{"reason":"permission.person_required","peer":"\#(peer)"}}}"#
    }

}
