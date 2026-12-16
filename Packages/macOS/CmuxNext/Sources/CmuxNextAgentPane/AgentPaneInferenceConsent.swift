public import CmuxNextDesign
public import Foundation

/// These two methods carry no credentials or consent. Only the app may obtain a device proof.
public nonisolated enum AgentPaneInferenceAction: String, Sendable {
    case status = "cloud.inference.status"
    case verify = "cloud.inference.verify"
}

/// `cloud.inference.consent {title, lines, agree, decline, value}`: the page asks the person, in the app's own
/// dialog, whether an included model's provider may retain and use their prompts and outputs (shared-data mode;
/// webviews `InferenceConsentHost.tsx`). The page words it (its catalog has the strings, and the numbers are the
/// backend's); the app draws it as every other cmux dialog and answers which button the person chose.
///
/// SECURITY: agreeing is the person's own choice. The Agree button takes no key
/// (``CmuxDialogButton/personOnly``), and its answer is "agree" only when the click in dispatch is the person's
/// own (``AgentPanePersonInput``): then, and only then, the app reserves one ticket for exactly this option set
/// (`session/set_config_option` of `cloud_inference` to ``value``), which the page redeems once. A posted click,
/// an Accessibility press, a script or a closed pane answers "decline" with no ticket, and the request itself
/// changes nothing: without the ticket the page's option set is refused like any other with no gesture.
public nonisolated struct AgentPaneInferenceConsent: Equatable, Sendable {
    public static let method = "cloud.inference.consent"
    /// The bridge option the agreement sets (cloud-ts `cmux-bridge`, `cloud_inference`).
    public static let option = "cloud_inference"
    /// What an agreement may set it to: the person's own, or a team admin's (the team's switch with it).
    public static let values: Set<String> = ["agree", "agree:team"]
    public static let agreeButton = "agree"
    public static let declineButton = "decline"
    static let identifier = "cmux.agentPane.inferenceConsent"

    public var title: String
    public var lines: [String]
    public var agree: String
    public var decline: String
    public var value: String

    public init?(params: [String: Any]?) {
        guard let params,
              let title = params["title"] as? String, (1...200).contains(title.count),
              let lines = params["lines"] as? [String], (1...8).contains(lines.count),
              lines.allSatisfy({ (1...1_000).contains($0.count) }),
              let agree = params["agree"] as? String, (1...80).contains(agree.count),
              let decline = params["decline"] as? String, (1...80).contains(decline.count),
              let value = params["value"] as? String, Self.values.contains(value) else { return nil }
        (self.title, self.lines, self.agree, self.decline, self.value) = (title, lines, agree, decline, value)
    }

    /// The dialog: the decline button answers Escape; Agree answers only a click (no key, no keycap).
    public var spec: CmuxDialogSpec {
        CmuxDialogSpec(title: title, lines: lines,
                       buttons: [CmuxDialogButton(id: Self.declineButton, title: decline, role: .cancel),
                                 CmuxDialogButton(id: Self.agreeButton, title: agree, role: .default, personOnly: true)],
                       identifier: Self.identifier)
    }

    /// The one frame an agreement's ticket is for.
    public var intent: AgentPaneGestureIntent? {
        AgentPaneGestureIntent(gestureParams: ["intent": [
            "method": "session/set_config_option",
            "params": ["configId": Self.option, "value": value],
        ] as [String: Any]])
    }

    /// The reply to the page: `{answer: "agree", ticket}` or `{answer: "decline"}`.
    public static func reply(agreed ticket: String?) -> [String: Any] {
        guard let ticket else { return AgentPaneReply.success(["answer": declineButton]) }
        return AgentPaneReply.success(["answer": agreeButton, "ticket": ticket])
    }
}
