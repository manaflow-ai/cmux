@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextWakeups
import Testing

/// Regression coverage for replaced DevTools execution contexts (such as initial `about:blank` right before
/// the target `cmux-page://` load commits) stopping sender-check retries without multi-second churn.
@MainActor
struct ChromiumPageHostBridgeReplacedContextTests {
    @Test func aFireAndForgetMessageFromAReplacedDocumentStopsAskingWithoutUnknownSenderChurn() async {
        let page = FakeChromiumPage()
        let bridge = ChromiumPageHostBridge(page: page, fireAndForget: [PageInputReadiness.handlerName, "cmuxPagePainted"])
        bridge.fireAndForgetRounds = 3
        bridge.fireAndForgetBackoff = Backoff(initial: .seconds(4), maximum: .seconds(4))
        page.answer = { method, params in
            guard method == "Runtime.evaluate",
                  params["expression"] as? String == ChromiumPageHostWire.senderExpression,
                  params["contextId"] as? Int == 1 else { return nil }
            return #"{"exceptionDetails":{"text":"Cannot find context with specified id"}}"#
        }
        // Initial about:blank (context 1) posts fire-and-forget readiness/paint right before the real load commits.
        bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PageInputReadiness.handlerName, "body": false], context: 1))
        bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": "cmuxPagePainted", "body": 0], context: 1))
        bridge.documentCommitted()

        let arrived: String? = await PageTestWait.value("committed document readiness") { done in
            bridge.onMessage = { name, body in done("\(name) \((body as? Bool) == true)") }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PageInputReadiness.handlerName, "body": true], context: 2))
        }
        #expect(arrived == "\(PageInputReadiness.handlerName) true")
        let deadContextAsks = page.calls.filter {
            $0.method == "Runtime.evaluate"
                && $0.params["expression"] as? String == ChromiumPageHostWire.senderExpression
                && $0.params["contextId"] as? Int == 1
        }.count
        #expect(deadContextAsks <= 2, "replaced context 1 should stop after one check instead of 12 retries across 4s rounds, got \(deadContextAsks)")
        #expect(bridge.unknownSenders == 0, "replaced about:blank context must not count as an unknown sender of the live page")
    }
}
