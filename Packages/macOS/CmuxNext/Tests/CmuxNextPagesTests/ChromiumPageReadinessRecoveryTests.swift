@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import Testing

@MainActor
struct ChromiumPageReadinessRecoveryTests {
    @Test func lostReadinessAsksForFreshVerifiedStateOnlyOnce() async {
        let page = FakeChromiumPage()
        let bridge = ChromiumPageHostBridge(page: page, fireAndForget: [PageInputReadiness.handlerName])
        bridge.fireAndForgetRounds = 0
        let resend = "__cmuxInputReadyResend"
        let checks = { page.calls.filter { $0.params["expression"] as? String == ChromiumPageHostWire.senderExpression }.count }
        var seen: [String] = []
        bridge.onMessage = { _, body in seen.append(body as? String ?? "") }
        page.answer = { _, params in
            params["expression"] as? String == ChromiumPageHostWire.senderExpression ? "{}" : nil
        }
        let asked: Bool? = await PageTestWait.value("ask for current state") { done in
            page.onCall = { if page.calls.contains(where: { ($0.params["expression"] as? String)?.contains(resend) == true }) { done(true) } }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PageInputReadiness.handlerName, "body": "lost"]))
        }
        #expect(asked == true)
        #expect(seen.isEmpty)
        let checkedAgain: Bool? = await PageTestWait.value("another unverified sender") { done in
            page.onCall = { if checks() == 2 * ChromiumPageHostBridge.senderTries { done(true) } }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PageInputReadiness.handlerName, "body": "lost again"]))
        }
        #expect(checkedAgain == true)
        page.onCall = nil
        page.answer = nil
        let ready: Bool? = await PageTestWait.value("checked readiness") { done in
            bridge.onMessage = { _, body in
                seen.append(body as? String ?? "")
                done(true)
            }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PageInputReadiness.handlerName, "body": "fresh"]))
        }
        #expect(ready == true)
        #expect(seen == ["fresh"])
        #expect(checks() == 2 * ChromiumPageHostBridge.senderTries + 1)
        #expect(bridge.unknownSenders == 2)
        #expect(bridge.pushes.scripts == 1)
    }
}
