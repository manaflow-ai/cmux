import JavaScriptCore
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import Foundation
import Testing

/// NIGHTLY 2026-12-14: quoting one reply expression again as a DevTools parameter
/// made Foundation request more than Chromium's allocator could give it.
@MainActor
struct ChromiumPageReplyTests {
    @Test func aLargeReplyReachesItsPromiseWithoutOneLargeDevToolsParameter() async throws {
        let page = FakeChromiumPage()
        let bridge = ChromiumPageHostBridge(page: page)
        let context = try #require(JSContext())
        context.evaluateScript("globalThis.\(ChromiumPageHostBridge.bindingName) = () => {};")
        context.evaluateScript(ChromiumPageHostBridge.pageScript(handlers: []))
        context.evaluateScript("""
        var reply;
        webkit.messageHandlers.cmuxPage.postMessage({id: 7}).then(value => { reply = value; });
        """)
        // Quotes, control characters and scalars that straddle a chunk boundary.
        let text = String(repeating: "🌱", count: 1_100_000) + "\"\\\n\u{0}é"
        bridge.install { _ in ["id": 7, "text": text] }
        var sizes: [Int] = []
        let settled: Bool? = await PageTestWait.value("large reply") { done in
            page.answer = { method, params in
                if method == "Runtime.callFunctionOn", let declaration = params["functionDeclaration"] as? String,
                   let args = params["arguments"] as? [[String: Any]] {
                    #expect(params["executionContextId"] as? Int == 19)
                    let arguments = args.compactMap { $0["value"] }
                    sizes.append(arguments.compactMap { ($0 as? String)?.utf8.count }.max() ?? 0)
                    context.evaluateScript("(\(declaration))").call(withArguments: arguments)
                } else if let expression = params["expression"] as? String, expression != ChromiumPageHostWire.senderExpression {
                    sizes.append(expression.utf8.count)
                    context.evaluateScript(expression)
                }
                if context.evaluateScript("reply !== undefined").toBool() { done(true) }
                return nil
            }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": "cmuxPage", "seq": 1, "body": ["id": 7]], context: 19))
        }
        page.answer = nil
        #expect(settled == true)
        #expect(context.evaluateScript("reply?.id").toInt32() == 7)
        let intact = context.evaluateScript("reply?.text").toString() == text
        #expect(intact)
        #expect(sizes.count > 1)
        #expect(sizes.allSatisfy { $0 > 0 && $0 <= ChromiumPageHostBridge.maximumBatchBytes })
        print("reply UTF-8 bytes=\(text.utf8.count) DevTools text sizes=\(sizes) intact=\(intact)")
    }
}
