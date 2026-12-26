import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The shared-data consent in the app's own dialog (`cloud.inference.consent`): the page words it, the app draws
/// it, and "agree" with its one ticket is answered only for the person's own click of Agree. A dismissal, the
/// decline button, a posted click or a call outside an event answers "decline" with no ticket.
@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneInferenceConsentTests {
    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }

    static let params: [String: Any] = [
        "title": "Get 3× more included usage?", "lines": ["The provider may retain and use your prompts and outputs."],
        "agree": "Agree and use", "decline": "Not now", "value": "agree",
    ]

    /// An event as if posted by process `source` (0: the HID system, the person's own input).
    static func event(source: Int64) throws -> NSEvent {
        let cgEvent = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: true)?.withoutHeldKeys())
        cgEvent.setIntegerValueField(.eventSourceUnixProcessID, value: source)
        return try #require(NSEvent(cgEvent: cgEvent))
    }

    @Test func statusAndVerificationTakeNoInputAndNeverGrantConsent() async {
        let model = AgentPaneModel(host: NoHost())
        var calls: [AgentPaneInferenceAction] = []
        model.onCloudInference = { action in
            calls.append(action)
            return AgentPaneReply.success(["verified": action == .verify])
        }
        model.onInferenceConsent = { _ in
            Issue.record("Status and device verification may not ask for consent")
            return AgentPaneInferenceConsent.reply(agreed: nil)
        }
        for action in [AgentPaneInferenceAction.status, .verify] {
            #expect(AgentPageOps.methods[action.rawValue] == action.rawValue)
            let request = AgentPaneRequest(body: ["method": action.rawValue, "params": [:] as [String: Any]])
            let reply = await model.respond(to: request)
            #expect(reply["ok"] as? Bool == true)
            #expect((reply["value"] as? [String: Bool])?["verified"] == (action == .verify))
            #expect(!model.transport.gestures.isAvailable)
            #expect(AgentPaneRequest(body: ["method": action.rawValue]) == .cloudInference(action))
            let invalid: [Any] = [["consent": true], ["challenge": "from-page"], ["team": "other"], "not an object", NSNull(), [Any]()]
            for input in invalid {
                let bad = AgentPaneRequest(body: ["method": action.rawValue, "params": input])
                if case .unsupported = bad {} else { Issue.record("Accepted input on a parameterless method") }
            }
        }
        #expect(calls == [.status, .verify])
    }

    @Test func theRequestTakesOnlyItsWordsAndAnAgreementValue() {
        #expect(AgentPaneInferenceConsent(params: Self.params) != nil)
        #expect(AgentPaneInferenceConsent(params: Self.params.merging(["value": "agree:team"]) { $1 })?.value == "agree:team")
        // Only an agreement: never another value of the option (revoke, a team switch, a purchase).
        for value in ["revoke", "team:on", "team:off", "checkout", "status", ""] {
            #expect(AgentPaneInferenceConsent(params: Self.params.merging(["value": value]) { $1 }) == nil, "\(value)")
        }
        #expect(AgentPaneInferenceConsent(params: Self.params.merging(["title": ""]) { $1 }) == nil)
        #expect(AgentPaneInferenceConsent(params: Self.params.merging(["lines": [String]()]) { $1 }) == nil)
        #expect(AgentPaneInferenceConsent(params: Self.params.filter { $0.key != "agree" }) == nil)
        #expect(AgentPaneInferenceConsent(params: nil) == nil)
        if case .cloudInferenceConsent = AgentPaneRequest(body: ["method": AgentPaneInferenceConsent.method, "params": Self.params]) {} else {
            Issue.record("cloud.inference.consent did not decode")
        }
        if case .cloudInferenceConsent = AgentPaneRequest(body: ["method": AgentPaneInferenceConsent.method,
                                                                 "params": Self.params.merging(["value": "revoke"]) { $1 }]) {
            Issue.record("a value that is not an agreement decoded")
        }
    }

    @Test func theDialogDeclinesOnEscapeAndAgreesOnlyOnAClick() throws {
        let ask = try #require(AgentPaneInferenceConsent(params: Self.params))
        let spec = ask.spec
        #expect(spec.title == "Get 3× more included usage?")
        #expect(spec.lines == ["The provider may retain and use your prompts and outputs."])
        #expect(spec.buttons.map(\.id) == [AgentPaneInferenceConsent.declineButton, AgentPaneInferenceConsent.agreeButton])
        #expect(spec.buttons.map(\.title) == ["Not now", "Agree and use"])
        #expect(spec.buttons[0].role == .cancel && !spec.buttons[0].personOnly)
        // No key presses Agree: it is the person's click or nothing.
        #expect(spec.buttons[1].personOnly && spec.buttons[1].key == nil)
    }

    @Test func theTicketIsForExactlyTheAgreementsOptionSet() throws {
        let own = try #require(AgentPaneInferenceConsent(params: Self.params)?.intent)
        #expect(own.method == "session/set_config_option")
        #expect(own.params == ["configId": AgentPaneJSONScalar("cloud_inference")!, "value": AgentPaneJSONScalar("agree")!])
        let team = try #require(AgentPaneInferenceConsent(params: Self.params.merging(["value": "agree:team"]) { $1 })?.intent)
        #expect(team.params["value"] == AgentPaneJSONScalar("agree:team"))
    }

    @Test func onlyThePersonsOwnClickOfAgreeIsAnAgreement() throws {
        let sources = EventSourceProcesses()
        let person = try Self.event(source: 0)
        let agree = CmuxDialogAnswer(button: AgentPaneInferenceConsent.agreeButton, role: .default)
        #expect(AgentPaneView.isPersonsAgreement(agree, event: person, sources: sources))
        // A click another process posted (a computer-use agent, a script), or a call outside any event.
        #expect(!AgentPaneView.isPersonsAgreement(agree, event: try Self.event(source: Int64(getpid()) + 1), sources: sources))
        #expect(!AgentPaneView.isPersonsAgreement(agree, event: nil, sources: sources))
        // The decline button, and a dialog that ended with no press (its pane closed), are never an agreement.
        let decline = CmuxDialogAnswer(button: AgentPaneInferenceConsent.declineButton, role: .cancel)
        #expect(!AgentPaneView.isPersonsAgreement(decline, event: person, sources: sources))
        let dismissed = CmuxDialogAnswer(button: AgentPaneInferenceConsent.agreeButton, role: .default, isDismissal: true)
        #expect(!AgentPaneView.isPersonsAgreement(dismissed, event: person, sources: sources))
    }

    @Test func anAgreementWithNoTicketLeavesNoGestureBehind() throws {
        let file = try #require(AgentPageTestRoot.page)
        let view = try #require(AgentPaneView(model: AgentPaneModel(host: NoHost()), source: .bundled(file)))
        defer { view.close() }
        let ask = try #require(AgentPaneInferenceConsent(params: Self.params))
        let agree = CmuxDialogAnswer(button: AgentPaneInferenceConsent.agreeButton, role: .default)
        // No connection to redeem a ticket on: none is given, and the click pays for nothing else.
        #expect(view.inferenceConsentTicket(ask, agree, event: try Self.event(source: 0)) == nil)
        #expect(!view.model.transport.gestures.isAvailable)
        // A posted click records nothing at all.
        #expect(view.inferenceConsentTicket(ask, agree, event: try Self.event(source: Int64(getpid()) + 1)) == nil)
        #expect(!view.model.transport.gestures.isAvailable)
    }

    @Test func theReplyNamesTheAnswerAndCarriesATicketOnlyForAnAgreement() {
        let agreed = AgentPaneInferenceConsent.reply(agreed: "ticket-1")
        #expect((agreed["value"] as? [String: Any])?["answer"] as? String == "agree")
        #expect((agreed["value"] as? [String: Any])?["ticket"] as? String == "ticket-1")
        let declined = AgentPaneInferenceConsent.reply(agreed: nil)
        #expect((declined["value"] as? [String: Any])?["answer"] as? String == "decline")
        #expect((declined["value"] as? [String: Any])?["ticket"] == nil)
    }

    @Test func aPaneWithNoViewAnswersUnsupportedSoThePageDrawsItsOwnSheet() async throws {
        let model = AgentPaneModel(host: NoHost())
        let ask = try #require(AgentPaneInferenceConsent(params: Self.params))
        let reply = await model.respond(to: .cloudInferenceConsent(ask))
        #expect(reply["ok"] as? Bool == false)
    }
}
