import JavaScriptCore
@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import CmuxNextSettings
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
        bridge.install { _ in ["id": 7, "text": text] as [String: Any] }
        var sizes: [Int] = []
        let settled: Bool? = await PageTestWait.value("large reply") { done in
            page.answer = { method, params in
                if method == "Runtime.callFunctionOn", let declaration = params["functionDeclaration"] as? String,
                   let args = params["arguments"] as? [[String: Any]] {
                    #expect(params["executionContextId"] as? Int == 19)
                    let arguments = args.compactMap { $0["value"] }
                    sizes.append(arguments.compactMap { ($0 as? String)?.utf8.count }.max() ?? 0)
                    _ = context.evaluateScript("(\(declaration))").call(withArguments: arguments)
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

    @Test func aFailedPieceReleasesTheGateAndSettlesTheOriginalCall() async throws {
        let page = FakeChromiumPage()
        let bridge = ChromiumPageHostBridge(page: page)
        let pipeline = PageScriptPipeline(evaluate: { _ in })
        let gate = try #require(pipeline.gate(always: true))
        await gate.reached()
        let value = JSONValue.string(String(repeating: "z", count: ChromiumPageHostBridge.maximumBatchBytes))
        bridge.install { _ in ChromiumPageReply(value: value, gate: gate) }
        var parts = 0
        page.answer = { method, _ in
            guard method == "Runtime.callFunctionOn" else { return nil }
            parts += 1
            return parts == 2 ? #"{"exceptionDetails":{"text":"interrupted"}}"# : nil
        }
        let released: Bool? = await PageTestWait.value("gate") { done in
            Task { await gate.opened(); done(true) }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": "cmuxPage", "seq": 5, "body": ["id": 77]]))
        }
        #expect(released == true)
        #expect(parts == 2)
        let call = try #require(page.calls.last)
        #expect(call.params["contextId"] as? Int == 9)
        let expression = try #require(call.params["expression"] as? String)
        let context = try #require(JSContext())
        context.evaluateScript("globalThis.__cmuxPageHostResolve = (seq, reply) => [seq, reply.id, reply.t].join(',');")
        #expect(context.evaluateScript(expression).toString() == "5,77,err")
    }

    @Test(arguments: [true, false])
    func onlyReplacingTheMainDocumentStopsTheReply(main: Bool) async throws {
        let page = FakeChromiumPage()
        let bridge = ChromiumPageHostBridge(page: page)
        let pipeline = PageScriptPipeline(evaluate: { _ in })
        let gate = try #require(pipeline.gate(always: true))
        await gate.reached()
        let value = JSONValue.string(String(repeating: "x", count: ChromiumPageHostBridge.maximumBatchBytes))
        bridge.install { _ in ChromiumPageReply(value: value, gate: gate) }
        var pieces = 0
        page.answer = { method, _ in
            guard method == "Runtime.callFunctionOn" else { return nil }
            pieces += 1
            if main {
                bridge.documentReplaced()
            } else {
                bridge.receive(devToolsMessage: #"{"method":"Page.frameNavigated","params":{"frame":{"parentId":"root"}}}"#)
            }
            return nil
        }
        let released: Bool? = await PageTestWait.value("navigation") { done in
            Task { await gate.opened(); done(true) }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": "cmuxPage", "seq": 1, "body": ["id": 8]]))
        }
        page.answer = nil
        #expect(released == true)
        #expect(pieces == (main ? 1 : 2))
    }

    @Test func theReplyLimitIncludesKeysAndJSONEscapes() async throws {
        let bytes = try await ChromiumPageReply.encode(.string("🌱"), limit: 6)
        #expect(bytes.count == 6)
        for value in [JSONValue.object(["large-key": .null]), .string("\u{0}")] {
            do {
                _ = try await ChromiumPageReply.encode(value, limit: 6)
                Issue.record("Oversized reply was accepted")
            } catch let error as PageError {
                #expect(error.code == "cmux.protocol.too_large")
            }
        }
    }
}
