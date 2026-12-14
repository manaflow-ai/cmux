#if os(iOS)
import CmuxMobileModel
import Foundation
import UIKit

/// App Review 5.1.2(i): before the first message goes to Chief, the person is told that
/// what they write, attach or say goes to the AI services that run Chief on their Mac, and
/// which companies those are (``ChiefAIProviders``, from the Mac's engine report), and agrees
/// ("Agree and Send"). An agreement covers the services it named: when Chief's engine moves to
/// another company (Codex after Claude, or an engine the phone cannot name), the next send asks
/// again for that one. Chief's info page turns sharing off again (``ChiefSettingsView``); with it
/// off, a send asks again.
///
/// Mock content (Debug, the mock account) sends nothing to any AI provider, so it counts
/// as agreed unless a launch sets the key explicitly
/// (`-cmuxMobile.chief.aiSharingConsent NO`, as the App Review gate's reviewer path does).
public enum ChiefAIConsent {
    /// Sharing on or off: on after an agreement, off after the info page's switch.
    public static let key = "cmuxMobile.chief.aiSharingConsent"
    /// What the agreements covered (``ChiefAIProviders/keys``). Absent beside a YES saved before
    /// the question named the engine's own company: that question named Anthropic (Claude) and
    /// OpenAI, so the YES still covers a Claude or Codex Chief (``legacyKeys``).
    public static let providersKey = "cmuxMobile.chief.aiSharingProviders"
    /// What a YES from the fixed question ("Anthropic (Claude) and OpenAI") agreed to.
    static let legacyKeys: Set<String> = [ChiefAIProviders.Provider.anthropic.rawValue,
                                          ChiefAIProviders.Provider.openai.rawValue]

    /// The person's own answer in this process. It wins over what UserDefaults reads back:
    /// a launch argument (`-cmuxMobile.chief.aiSharingConsent NO`) sits in the argument
    /// domain, which shadows the stored YES, so "Agree and Send" asked again and again and
    /// the draft never went (the App Review gate's reviewer path, run 45334322455).
    /// Written and read on the main thread only (the alert's action, Chief's info toggle, the send gate).
    nonisolated(unsafe) private static var answered: Bool?

    /// Sharing is on (an agreement stands and was not turned off). The services it covers are
    /// ``isGranted(for:)``'s question.
    public static var isOn: Bool {
        if let answered { return answered }
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: key) != nil else { return DeveloperOptions.mockContentEnabled }
        return defaults.bool(forKey: key)
    }

    /// Whether a message may go to `providers` without asking: sharing is on and an agreement
    /// covered each of them.
    public static func isGranted(for providers: ChiefAIProviders) -> Bool {
        guard isOn else { return false }
        let defaults = UserDefaults.standard
        // Mock content with no answer yet: nothing goes to any AI, nothing to ask.
        if answered == nil, defaults.object(forKey: key) == nil { return true }
        return providers.keys.isSubset(of: agreedKeys)
    }

    /// The services the standing agreements covered.
    static var agreedKeys: Set<String> {
        guard let stored = UserDefaults.standard.stringArray(forKey: providersKey) else { return legacyKeys }
        return Set(stored)
    }

    /// "Agree and Send", or sharing turned on in Chief's info: `providers` join what is agreed.
    public static func agree(to providers: ChiefAIProviders) {
        let before: Set<String> = isOn ? agreedKeys : []
        answered = true
        UserDefaults.standard.set(true, forKey: key)
        UserDefaults.standard.set(before.union(providers.keys).sorted(), forKey: providersKey)
    }

    /// Sharing turned off in Chief's info: every agreement ends, and the next send asks again.
    public static func withdraw() {
        answered = false
        UserDefaults.standard.set(false, forKey: key)
        UserDefaults.standard.set([String](), forKey: providersKey)
    }

    /// Tests: forget this process's answer, so UserDefaults decides again.
    static func forgetAnswerForTesting() { answered = nil }

    static var title: String {
        String(localized: "mobile.chief.aiConsent.title", defaultValue: "Chief Uses AI", bundle: .module)
    }

    /// The question's text for `providers`: the companies by name when the phone knows each
    /// one, else the coding agent's AI service, never a company it cannot vouch for.
    static func message(for providers: ChiefAIProviders) -> String {
        guard let list = providers.list else {
            return String(localized: "mobile.chief.aiConsent.message.generic",
                          defaultValue: "To answer, Chief sends what you write, attach or say to the AI service of the coding agent Chief uses on your Mac. That service processes it to write replies, as cmux's Privacy Policy describes. You can turn this off in Chief's info.",
                          bundle: .module)
        }
        let format = String(localized: "mobile.chief.aiConsent.message.named",
                            defaultValue: "To answer, Chief sends what you write, attach or say to the third-party AI models that run it on your Mac: %@. They process it to write replies, as cmux's Privacy Policy describes. You can turn this off in Chief's info.",
                            bundle: .module)
        return String(format: format, list)
    }

    /// Chief's info footer under "Share Messages with AI": who the replies come from, then `report`.
    static func footer(for providers: ChiefAIProviders, report: String) -> String {
        guard let list = providers.list else {
            let format = String(localized: "mobile.chief.aiConsent.footer.generic",
                                defaultValue: "Chief's replies come from the AI service of the coding agent Chief uses on your Mac. With sharing off, Chief asks before your next message. %@",
                                bundle: .module)
            return String(format: format, report)
        }
        let format = String(localized: "mobile.chief.aiConsent.footer",
                            defaultValue: "Chief's replies come from third-party AI models: %@. With sharing off, Chief asks before your next message. %@",
                            bundle: .module)
        return String(format: format, list, report)
    }

    static var agreeTitle: String {
        String(localized: "mobile.chief.aiConsent.agree", defaultValue: "Agree and Send", bundle: .module)
    }

    static var privacyTitle: String {
        String(localized: "mobile.chief.aiConsent.privacy", defaultValue: "Privacy Policy", bundle: .module)
    }

    static var notNowTitle: String {
        String(localized: "mobile.chief.aiConsent.notNow", defaultValue: "Not Now", bundle: .module)
    }

    static let privacyURL = URL(string: "https://cmux.com/privacy-policy")!

    /// The alert asked before a send to `providers`. `agreed` runs after the person agrees;
    /// Not Now keeps the draft in the composer and sends nothing.
    @MainActor
    static func alert(for providers: ChiefAIProviders, agreed: @escaping () -> Void) -> UIAlertController {
        let alert = UIAlertController(title: title, message: message(for: providers), preferredStyle: .alert)
        alert.view.accessibilityIdentifier = "chief.aiConsent"
        alert.addAction(UIAlertAction(title: agreeTitle, style: .default) { _ in
            agree(to: providers)
            agreed()
        })
        alert.addAction(UIAlertAction(title: privacyTitle, style: .default) { _ in
            UIApplication.shared.open(privacyURL)
        })
        alert.addAction(UIAlertAction(title: notNowTitle, style: .cancel))
        alert.preferredAction = alert.actions.first
        return alert
    }
}

/// App Review 1.2 and 4.7.1: a way to report a reply from Chief (or a message in a
/// conversation) that is offensive or wrong. It opens a prefilled email to cmux; with no
/// Mail account on the device it opens the support page, which lists the same address.
public enum ChiefReport {
    static let address = "founders@cmux.com"
    static let supportURL = URL(string: "https://cmux.com/support")!

    static var title: String {
        String(localized: "mobile.chief.report.title", defaultValue: "Report a Response…", bundle: .module)
    }

    static var footer: String {
        String(localized: "mobile.chief.report.footer",
                defaultValue: "Report a reply that is offensive, harmful or wrong. cmux reads every report.",
                bundle: .module)
    }

    static func mailURL(conversationID: String?) -> URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = address
        let subject = String(localized: "mobile.chief.report.subject", defaultValue: "Report a Chief response", bundle: .module)
        var body = String(localized: "mobile.chief.report.body", defaultValue: "What was wrong with the response:\n\n", bundle: .module)
        if let conversationID { body += "\n\nConversation: \(conversationID)" }
        parts.queryItems = [URLQueryItem(name: "subject", value: subject), URLQueryItem(name: "body", value: body)]
        return parts.url
    }

    @MainActor
    static func open(conversationID: String?) {
        guard let mail = mailURL(conversationID: conversationID) else {
            UIApplication.shared.open(supportURL)
            return
        }
        UIApplication.shared.open(mail) { opened in
            if !opened { UIApplication.shared.open(supportURL) }
        }
    }
}
#endif
