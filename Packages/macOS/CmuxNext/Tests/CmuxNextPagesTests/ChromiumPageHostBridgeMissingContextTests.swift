@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextWakeups
import Foundation
import Testing

/// Regression tests for permanently destroyed V8 execution contexts during post-update navigation/reload.
@MainActor
struct ChromiumPageHostBridgeMissingContextTests {
    private struct MissingContextError: Error, CustomStringConvertible {
        var description: String {
            #"javaScript("{\"code\":-32000,\"message\":\"Cannot find context with specified id\"}")"#
        }
    }

    private static func senderAsks(_ page: FakeChromiumPage) -> Int {
        page.calls.filter {
            $0.method == "Runtime.evaluate" && $0.params["expression"] as? String == ChromiumPageHostWire.senderExpression
        }.count
    }

    @Test func aDestroyedContextStopsSenderChecksImmediatelyAndResetsOnDocumentReplace() async throws {
        let page = FakeChromiumPage()
        let bridge = ChromiumPageHostBridge(page: page, fireAndForget: ["cmuxInputReady"])
        bridge.fireAndForgetRounds = 3
        bridge.fireAndForgetBackoff = Backoff(initial: .milliseconds(5), maximum: .milliseconds(20), multiplier: 2, jitter: 0)
        bridge.install { _ in ["ok": true] }
        var failMissing = true
        page.throwingAnswer = { method, params in
            guard failMissing, method == "Runtime.evaluate",
                  params["expression"] as? String == ChromiumPageHostWire.senderExpression else { return nil }
            throw MissingContextError()
        }

        let firstDone: Bool? = await PageTestWait.value("first dead sender check") { done in
            page.onCall = { if Self.senderAsks(page) == 1 { done(true) } }
            #expect(bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": "cmuxInputReady", "body": true], context: 1)))
        }
        #expect(firstDone == true)
        try await Task.sleep(for: .milliseconds(40))
        // Follow-up message on the same destroyed context must hit missingContexts (0 DevTools calls).
        #expect(bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": "cmuxPage", "seq": 1, "body": ["op": "ping"]], context: 1)))
        try await Task.sleep(for: .milliseconds(30))
        #expect(Self.senderAsks(page) == 1, "destroyed context retried \(Self.senderAsks(page)) times instead of stopping after 1")
        let deadReplies = page.calls.filter {
            $0.method == "Runtime.evaluate" && ($0.params["expression"] as? String)?.contains("resolve") == true
        }
        #expect(deadReplies.isEmpty, "must not evaluate reply into an already-destroyed context")

        // After documentReplaced(), a new renderer reusing context 1 succeeds normally.
        failMissing = false
        bridge.documentReplaced()
        let resolve = ChromiumPageHostWire.resolveExpression(seq: 2, reply: ["ok": true])
        let recovered: Bool? = await PageTestWait.value("recovered reply") { done in
            page.onCall = {
                if page.calls.contains(where: { $0.params["expression"] as? String == resolve }) { done(true) }
            }
            #expect(bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": "cmuxPage", "seq": 2, "body": ["op": "ping"]], context: 1)))
        }
        #expect(recovered == true)
        #expect(Self.senderAsks(page) == 2)
    }
}
