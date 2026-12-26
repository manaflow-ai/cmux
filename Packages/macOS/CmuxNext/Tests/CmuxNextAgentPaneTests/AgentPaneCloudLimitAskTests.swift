import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// A Cloud plan limit in the app's own dialog (`cloud.limit.ask`): the page words it, the app draws it, and a
/// paying button is answered only for the person's own click of it. A dismissal, Later, a posted click or a call
/// outside an event answers "later" and records no gesture.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneCloudLimitAskTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    static let params: [String: Any] = [
        "title": "You've used up your included model usage for now.",
        "lines": ["Upgrade your plan or buy usage credits to keep going.", "5-hour limit. 100% used"],
        "upgrade": "Upgrade to cmux NEXT Pro", "credits": "Buy usage credits", "later": "Later",
    ]

    /// An event as if posted by process `source` (0: the HID system, the person's own input).
    static func event(source: Int64) throws -> NSEvent {
        let cgEvent = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)?.withoutHeldKeys())
        cgEvent.setIntegerValueField(.eventSourceUnixProcessID, value: source)
        return try #require(NSEvent(cgEvent: cgEvent))
    }

    @Test func theRequestTakesItsWordsAndAtLeastOneWayToPay() {
        #expect(AgentPaneCloudLimitAsk(params: Self.params) != nil)
        #expect(AgentPaneCloudLimitAsk(params: Self.params.filter { $0.key != "credits" })?.credits == nil)
        #expect(AgentPaneCloudLimitAsk(params: Self.params.filter { $0.key != "upgrade" })?.upgrade == nil)
        // No way to pay is no dialog; a button that is not short words is refused, never dropped.
        #expect(AgentPaneCloudLimitAsk(params: Self.params.filter { $0.key != "credits" && $0.key != "upgrade" }) == nil)
        #expect(AgentPaneCloudLimitAsk(params: Self.params.merging(["upgrade": 1]) { $1 }) == nil)
        #expect(AgentPaneCloudLimitAsk(params: Self.params.merging(["credits": ""]) { $1 }) == nil)
        #expect(AgentPaneCloudLimitAsk(params: Self.params.merging(["title": ""]) { $1 }) == nil)
        #expect(AgentPaneCloudLimitAsk(params: Self.params.merging(["lines": [String]()]) { $1 }) == nil)
        #expect(AgentPaneCloudLimitAsk(params: Self.params.filter { $0.key != "later" }) == nil)
        #expect(AgentPaneCloudLimitAsk(params: nil) == nil)
        if case .cloudLimitAsk = AgentPaneRequest(body: ["method": AgentPaneCloudLimitAsk.method, "params": Self.params]) {} else {
            Issue.record("cloud.limit.ask did not decode")
        }
    }

    @Test func laterAnswersEscapeAndThePayingButtonsAnswerOnlyAClick() throws {
        let spec = try #require(AgentPaneCloudLimitAsk(params: Self.params)).spec
        #expect(spec.title == "You've used up your included model usage for now.")
        #expect(spec.buttons.map(\.id) == [AgentPaneCloudLimitAsk.laterButton, AgentPaneCloudLimitAsk.creditsButton, AgentPaneCloudLimitAsk.upgradeButton])
        #expect(spec.buttons.map(\.title) == ["Later", "Buy usage credits", "Upgrade to cmux NEXT Pro"])
        #expect(spec.buttons[0].role == .cancel && !spec.buttons[0].personOnly)
        #expect(spec.buttons[1].role == .normal && spec.buttons[1].personOnly && spec.buttons[1].key == nil)
        #expect(spec.buttons[2].role == .default && spec.buttons[2].personOnly && spec.buttons[2].key == nil)
        // With no larger plan, the credits button is the filled one.
        let only = try #require(AgentPaneCloudLimitAsk(params: Self.params.filter { $0.key != "upgrade" })).spec
        #expect(only.buttons.map(\.id) == [AgentPaneCloudLimitAsk.laterButton, AgentPaneCloudLimitAsk.creditsButton])
        #expect(only.buttons[1].role == .default)
    }

    @Test func onlyThePersonsOwnClickOfAPayingButtonIsAnsweredAndRecorded() throws {
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file)))
        defer { view.close() }
        let person = try Self.event(source: 0)
        let posted = try Self.event(source: Int64(getpid()) + 1)
        let upgrade = CmuxDialogAnswer(button: AgentPaneCloudLimitAsk.upgradeButton, role: .default)
        // A click another process posted, or a call outside any event: no answer, no gesture.
        #expect(view.cloudLimitChoice(upgrade, event: posted) == nil)
        #expect(view.cloudLimitChoice(upgrade, event: nil) == nil)
        // Later, and a dialog that ended with no press (its pane closed).
        #expect(view.cloudLimitChoice(CmuxDialogAnswer(button: AgentPaneCloudLimitAsk.laterButton, role: .cancel), event: person) == nil)
        #expect(view.cloudLimitChoice(CmuxDialogAnswer(button: AgentPaneCloudLimitAsk.upgradeButton, role: .default, isDismissal: true), event: person) == nil)
        #expect(!view.model.transport.gestures.isAvailable)
        // The person's own click: the button, and the gesture the page's follow-up spends.
        #expect(view.cloudLimitChoice(upgrade, event: person) == AgentPaneCloudLimitAsk.upgradeButton)
        #expect(view.model.transport.gestures.isAvailable)
        let credits = CmuxDialogAnswer(button: AgentPaneCloudLimitAsk.creditsButton, role: .normal)
        #expect(view.cloudLimitChoice(credits, event: person) == AgentPaneCloudLimitAsk.creditsButton)
    }

    @Test func theReplyNamesTheAnswer() {
        #expect((AgentPaneCloudLimitAsk.reply("upgrade")["value"] as? [String: Any])?["answer"] as? String == "upgrade")
        #expect((AgentPaneCloudLimitAsk.reply(nil)["value"] as? [String: Any])?["answer"] as? String == "later")
    }

    @Test func aPaneWithNoViewAnswersUnsupportedSoThePageDrawsItsOwnSheet() async throws {
        let model = AgentPaneModel(host: NoHost())
        let ask = try #require(AgentPaneCloudLimitAsk(params: Self.params))
        let reply = await model.respond(to: .cloudLimitAsk(ask))
        #expect(reply["ok"] as? Bool == false)
    }
}
