@testable import CmuxNextPages
import CmuxNextPagesTestSupport
import Foundation
import Testing

/// Nightly 2026-12-02: every sender check of some chat pages' contexts failed ("Cannot find context with
/// specified id", 787 in about 5 h), so their first-paint report and input readiness were dropped and the
/// chats sat on their loading cover. A fire-and-forget message whose sender never answers is stood in for
/// by the main frame's own state (``ChromiumPageHostBridge``), never by the message itself.
@MainActor
struct ChromiumPageHostMainFrameRecoveryTests {
    private static let gone = #"{"code":-32000,"message":"Cannot find context with specified id"}"#

    /// A page whose every sender check fails; the main frame answers its paint mark with `painted`
    /// (nil: not painted yet).
    private static func page(painted: Int?) -> FakeChromiumPage {
        let page = FakeChromiumPage()
        page.answer = { method, params in
            guard method == "Runtime.evaluate" else { return nil }
            switch params["expression"] as? String {
            case ChromiumPageHostWire.senderExpression:
                return #"{"exceptionDetails":{"text":"\#(gone)"}}"#
            case ChromiumPageHostWire.paintedExpression:
                #expect(params["contextId"] == nil, "the paint mark was read from the failing context, not the main frame")
                return painted.map { #"{"result":{"type":"number","value":\#($0)}}"# } ?? #"{"result":{"type":"object","subtype":"null","value":null}}"#
            default:
                return nil
            }
        }
        return page
    }

    private static func bridge(_ page: FakeChromiumPage) -> ChromiumPageHostBridge {
        let bridge = ChromiumPageHostBridge(page: page, fireAndForget: [PagePaintProbe.handlerName, PageInputReadiness.handlerName])
        bridge.fireAndForgetRounds = 0
        return bridge
    }

    /// Lets the bridge's pending answers run (a negative check: nothing more arrives).
    private static func settle() async {
        for _ in 0..<20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(100))
        for _ in 0..<20 { await Task.yield() }
    }

    private static func paintReads(_ page: FakeChromiumPage) -> Int {
        page.calls.filter { $0.params["expression"] as? String == ChromiumPageHostWire.paintedExpression }.count
    }

    @Test func aFirstPaintReportWhoseSenderNeverAnswersIsReadFromTheMainFrame() async {
        let page = Self.page(painted: 1234)
        let bridge = Self.bridge(page)
        var reached = 0
        bridge.onFirstMessage = { reached += 1 }
        let arrived: String? = await PageTestWait.value("first paint") { done in
            bridge.onMessage = { name, body in done("\(name) \(body)") }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PagePaintProbe.handlerName, "body": 7], context: 1))
        }
        #expect(arrived == "\(PagePaintProbe.handlerName) 1234")
        #expect(bridge.unknownSenders == 1)
        #expect(bridge.recoveredFromMainFrame == 1)
        // The recovered paint counts as the page reaching the host: the Chromium session's no-message deadline ends.
        #expect(reached == 1, "a recovered first paint left the no-message deadline running")
    }

    @Test func aMainFrameThatHasNotPaintedReportsNothing() async {
        let page = Self.page(painted: nil)
        let bridge = Self.bridge(page)
        var messages: [String] = []
        var reached = 0
        bridge.onFirstMessage = { reached += 1 }
        bridge.onMessage = { name, _ in messages.append(name) }
        let read: Bool? = await PageTestWait.value("paint read") { done in
            page.onCall = { if Self.paintReads(page) == 1 { done(true) } }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PagePaintProbe.handlerName, "body": 7], context: 1))
        }
        #expect(read == true)
        // The answer is handled on the next turns.
        await Self.settle()
        #expect(messages.isEmpty)
        #expect(reached == 0)
        #expect(bridge.recoveredFromMainFrame == 0)
    }

    @Test func anInputReadinessWhoseSenderNeverAnswersIsAskedOfTheMainFrameAgain() async {
        let page = Self.page(painted: nil)
        let bridge = Self.bridge(page)
        let resent: Bool? = await PageTestWait.value("readiness resend") { done in
            page.onCall = {
                if page.calls.contains(where: { call in
                    call.params["contextId"] == nil
                        && (call.params["expression"] as? String)?.contains(ChromiumPageHostBridge.inputReadinessResend) == true
                }) { done(true) }
            }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PageInputReadiness.handlerName, "body": 1], context: 1))
        }
        #expect(resent == true)
        #expect(bridge.recoveredFromMainFrame == 1)
    }

    /// A page whose resent readiness fails again does not loop: each name is recovered a few times per document.
    @Test func recoveriesAreBoundedPerDocument() async {
        let page = Self.page(painted: nil)
        let bridge = Self.bridge(page)
        let limit = ChromiumPageHostBridge.maximumRecoveries
        let sent = limit + 3
        for _ in 0..<sent {
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PagePaintProbe.handlerName, "body": 7], context: 1))
        }
        let start = ContinuousClock.now
        while bridge.unknownSenders < sent, ContinuousClock.now - start < .seconds(20) { await Self.settle() }
        #expect(bridge.unknownSenders == sent)
        await Self.settle()
        #expect(Self.paintReads(page) == limit)
        // A new document recovers again.
        bridge.documentCommitted()
        let again: Bool? = await PageTestWait.value("next document") { done in
            page.onCall = { if Self.paintReads(page) == limit + 1 { done(true) } }
            bridge.receive(devToolsMessage: FakeChromiumPage.bindingCall(["name": PagePaintProbe.handlerName, "body": 7], context: 2))
        }
        #expect(again == true)
    }

    @Test func thePaintMarkAnswerIsReadStrictly() {
        #expect(ChromiumPageHostWire.painted(evaluation: #"{"result":{"type":"number","value":88}}"#) == 88)
        #expect(ChromiumPageHostWire.painted(evaluation: #"{"result":{"type":"object","subtype":"null","value":null}}"#) == nil)
        #expect(ChromiumPageHostWire.painted(evaluation: #"{"result":{"type":"boolean","value":true}}"#) == nil)
        #expect(ChromiumPageHostWire.painted(evaluation: #"{"exceptionDetails":{"text":"x"},"result":{"value":3}}"#) == nil)
    }
}
