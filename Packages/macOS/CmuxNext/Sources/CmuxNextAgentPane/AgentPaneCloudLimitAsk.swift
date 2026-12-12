public import CmuxNextDesign
public import Foundation

/// `cloud.limit.ask {title, lines, upgrade?, credits?, later}`: a Cloud plan limit the person hit (the plan's included
/// model usage, its machine minutes), asked in the app's own dialog with the two ways to pay past it: a larger plan
/// and usage credits (webviews `CloudLimitActions.tsx`). The page words it (its catalog has the strings, and the
/// numbers are the backend's); the app draws it as every other cmux dialog and answers which button the person chose.
///
/// SECURITY: the answer opens a checkout, so it is the person's own choice. The two paying buttons take no key
/// (``CmuxDialogButton/personOnly``), and their answer is given only when the click in dispatch is the person's own
/// (``AgentPanePersonInput``): then the click is recorded as this pane's gesture, which the page's one follow-up
/// (`cloud.plan.subscribe`, or the credits checkout) spends. A posted click, an Accessibility press, a script, Escape
/// or a closed pane answers "later" and records nothing. The request itself opens nothing and changes nothing.
public nonisolated struct AgentPaneCloudLimitAsk: Equatable, Sendable {
    public static let method = "cloud.limit.ask"
    public static let upgradeButton = "upgrade"
    public static let creditsButton = "credits"
    public static let laterButton = "later"
    static let identifier = "cmux.agentPane.cloudLimit"

    public var title: String
    public var lines: [String]
    /// The Upgrade button's words ("Upgrade to cmux NEXT Pro"); nil: no larger plan lifts this limit.
    public var upgrade: String?
    /// The credits button's words ("Buy usage credits"); nil: credits do not cover this limit.
    public var credits: String?
    public var later: String

    public init?(params: [String: Any]?) {
        guard let params,
              let title = params["title"] as? String, (1...200).contains(title.count),
              let lines = params["lines"] as? [String], (1...8).contains(lines.count),
              lines.allSatisfy({ (1...1_000).contains($0.count) }),
              let later = params["later"] as? String, (1...80).contains(later.count) else { return nil }
        let upgrade = params["upgrade"] as? String
        let credits = params["credits"] as? String
        // A button named with anything but short words is refused, never dropped: the page would wait on a card
        // that lacks the button it asked for.
        guard (params["upgrade"] == nil) == (upgrade == nil), (params["credits"] == nil) == (credits == nil),
              upgrade.map({ (1...80).contains($0.count) }) ?? true,
              credits.map({ (1...80).contains($0.count) }) ?? true,
              upgrade != nil || credits != nil else { return nil }
        (self.title, self.lines, self.upgrade, self.credits, self.later) = (title, lines, upgrade, credits, later)
    }

    /// The dialog: Later answers Escape; the paying buttons answer only a click (no key, no keycap). Upgrade is
    /// the filled one when there is a larger plan, else the credits button.
    public var spec: CmuxDialogSpec {
        var buttons = [CmuxDialogButton(id: Self.laterButton, title: later, role: .cancel)]
        if let credits {
            buttons.append(CmuxDialogButton(id: Self.creditsButton, title: credits, role: upgrade == nil ? .default : .normal, personOnly: true))
        }
        if let upgrade {
            buttons.append(CmuxDialogButton(id: Self.upgradeButton, title: upgrade, role: .default, personOnly: true))
        }
        return CmuxDialogSpec(title: title, lines: lines, buttons: buttons, identifier: Self.identifier)
    }

    /// The reply to the page: `{answer: "upgrade" | "credits" | "later"}`. `choice`: the paying button the person
    /// clicked, nil for anything else.
    public static func reply(_ choice: String?) -> [String: Any] {
        AgentPaneReply.success(["answer": choice ?? laterButton])
    }
}
