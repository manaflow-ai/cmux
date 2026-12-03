import CmuxConversationCore
import CmuxConversationUI
import CmuxDesignSystem
import Foundation
import LinkPresentation
import UIKit

/// Chief's page menu, the conversation header's trailing button: Invite to cmux, the Chief zoom
/// (Zoom In, Zoom Out and Actual Size, as the Mac's Chief) and Report a Response.
enum ChiefPageMenu {
    /// The header glyph and its spoken label.
    static let symbol = "ellipsis"
    static let title = "More"

    static let zoomInTitle = "Zoom In"
    static let zoomOutTitle = "Zoom Out"
    static let actualSizeTitle = "Actual Size"

    /// The zoom section's title with the size now, as the Mac's zoom indicator shows it.
    static func textSizeTitle(percent: Int) -> String {
        "Text Size: \((Double(percent) / 100).formatted(.percent))"
    }
}

extension ChiefConversationContainer {
    /// The person's own text size: the container's traits (the conversation's carry the zoom).
    var systemTextSize: ConversationTextSize {
        ConversationTextSize(traitCollection.preferredContentSizeCategory) ?? .standard
    }

    func installPageMenu() {
        let invite = UIAction(title: ChiefInvite.actionTitle, image: UIImage(systemName: ChiefInvite.symbol)) { [weak self] _ in
            guard let self else { return }
            self.presentInvite(anchor: self.packageView("conversation.header.trailing"))
        }
        // Built each time the menu opens, so the size and what can still zoom are current.
        let zoom = UIDeferredMenuElement.uncached { [weak self] completion in
            completion(self.map { [$0.zoomMenu()] } ?? [])
        }
        // Report an offensive or wrong reply.
        let report = UIAction(title: ChiefReport.title, image: UIImage(systemName: "exclamationmark.bubble")) { [weak self] _ in
            ChiefReport.open(conversationID: self?.model.conversationID)
        }
        conversation.headerActionMenu = UIMenu(children: [invite, zoom, UIMenu(options: .displayInline, children: [report])])
        applyTextZoom()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (container: ChiefConversationContainer, _: UITraitCollection) in
            container.applyTextZoom()
        }
    }

    func zoomMenu() -> UIMenu {
        let zoom = model.zoom
        let system = systemTextSize
        let zoomIn = UIAction(title: ChiefPageMenu.zoomInTitle, image: UIImage(systemName: "plus.magnifyingglass"),
                              attributes: zoom.canZoomIn(system: system) ? [] : .disabled) { [weak self] _ in
            guard let self else { return }
            self.model.zoom.zoomIn(system: self.systemTextSize)
            self.applyTextZoom()
        }
        let zoomOut = UIAction(title: ChiefPageMenu.zoomOutTitle, image: UIImage(systemName: "minus.magnifyingglass"),
                               attributes: zoom.canZoomOut(system: system) ? [] : .disabled) { [weak self] _ in
            guard let self else { return }
            self.model.zoom.zoomOut(system: self.systemTextSize)
            self.applyTextZoom()
        }
        let actual = UIAction(title: ChiefPageMenu.actualSizeTitle, image: UIImage(systemName: "1.magnifyingglass"),
                              attributes: zoom.percent(system: system) == 100 ? .disabled : []) { [weak self] _ in
            self?.model.zoom.actualSize()
            self?.applyTextZoom()
        }
        return UIMenu(title: ChiefPageMenu.textSizeTitle(percent: zoom.percent(system: system)), options: .displayInline,
                      children: [zoomIn, zoomOut, actual])
    }

    /// The conversation draws at the saved zoom over the person's own size.
    func applyTextZoom() {
        conversation.textSize = model.zoom.textSize(system: systemTextSize)
    }

    /// Invite to cmux: the system share sheet with a short note and the public link.
    func presentInvite(anchor: UIView? = nil) {
        guard presentedViewController == nil, conversation.presentedViewController == nil else { return }
        view.endEditing(true)
        let sheet = ChiefInvite.shareSheet()
        if let popover = sheet.popoverPresentationController {
            if let anchor {
                popover.sourceView = anchor
                popover.sourceRect = anchor.bounds
            } else {
                popover.sourceView = view
                popover.sourceRect = CGRect(x: view.bounds.maxX - 44, y: view.safeAreaInsets.top, width: 1, height: 1)
            }
        }
        present(sheet, animated: true)
    }
}

/// "Invite to cmux": shares a short note and the public cmux link through the system share
/// sheet. It is not the team invite (Settings), which adds someone to a team; this one only
/// points at cmux. No referral or tracking parameters.
enum ChiefInvite {
    /// The public cmux site.
    static let url = URL(string: "https://cmux.com") ?? URL(fileURLWithPath: "/")
    /// The note above the link.
    static let message = "I'm using cmux to run my coding agents from my phone. Try it:"
    static let actionTitle = "Invite to cmux"
    static let symbol = "person.badge.plus"

    /// The share sheet's preview (and the link's title in apps that read it).
    static func metadata(icon: NSItemProvider? = nil) -> LPLinkMetadata {
        let metadata = LPLinkMetadata()
        metadata.originalURL = url
        metadata.url = url
        metadata.title = "cmux"
        metadata.iconProvider = icon
        return metadata
    }

    /// The share sheet: the note, then the link with its preview.
    @MainActor static func shareSheet() -> UIActivityViewController {
        UIActivityViewController(activityItems: [message, LinkItem()], applicationActivities: nil)
    }

    /// This app's icon: the PNG the asset compiler writes next to the binary for
    /// `CFBundleIconFiles`, read from its file (the icon's catalog entry can't be loaded by name).
    @MainActor static func appIcon() -> UIImage? {
        let primary = (Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any])?["CFBundlePrimaryIcon"] as? [String: Any]
        for base in ((primary?["CFBundleIconFiles"] as? [String]) ?? []).reversed() {
            for suffix in ["@3x", "@2x", ""] {
                if let path = Bundle.main.path(forResource: base + suffix, ofType: "png"),
                   let image = UIImage(contentsOfFile: path) {
                    return image
                }
            }
        }
        return nil
    }

    /// The link, with the preview the share sheet draws at its top.
    final class LinkItem: NSObject, UIActivityItemSource {
        private let metadata: LPLinkMetadata

        @MainActor override init() {
            metadata = ChiefInvite.metadata(icon: ChiefInvite.appIcon().map { NSItemProvider(object: $0) })
            super.init()
        }

        func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { ChiefInvite.url }

        func activityViewController(_ controller: UIActivityViewController,
                                    itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
            ChiefInvite.url
        }

        func activityViewController(_ controller: UIActivityViewController,
                                    subjectForActivityType activityType: UIActivity.ActivityType?) -> String {
            "Try cmux"
        }

        func activityViewControllerLinkMetadata(_ controller: UIActivityViewController) -> LPLinkMetadata? {
            metadata
        }
    }
}

/// Before the first message goes to a Chief that shares with AI providers, the person is told
/// that what they write, attach or say goes to the third-party AI models that run Chief, and
/// which providers those are, and agrees ("Agree and Send"). Chief's info page turns it off
/// again; with it off, a send asks again. Saved on this phone, one answer for every Chief.
@MainActor
final class ChiefAIConsent {
    static let key = "cmuxMobile.chief.aiSharingConsent"

    /// The person's own answer in this screen. It wins over what the defaults read back: a
    /// launch argument sits in the argument domain, which shadows the stored answer.
    private var answered: Bool?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var isGranted: Bool {
        if let answered { return answered }
        return defaults.bool(forKey: Self.key)
    }

    func set(_ granted: Bool) {
        answered = granted
        defaults.set(granted, forKey: Self.key)
    }

    /// The providers named to the person.
    static let providers = "Anthropic (Claude) and OpenAI"
    static let title = "Chief Uses AI"
    static let message = "To answer, Chief sends what you write, attach or say to the third-party AI models that run it and your agents, from cmux Cloud or your Mac: \(providers). They process it to write replies, as cmux's Privacy Policy describes. You can turn this off in Chief's info."
    static let agreeTitle = "Agree and Send"
    static let privacyTitle = "Privacy Policy"
    static let notNowTitle = "Not Now"
    static let toggleTitle = "Share Messages with AI"
    static let footer = "Chief's replies come from third-party AI models: \(providers). With sharing off, Chief asks before your next message. \(ChiefReport.footer)"
    static let privacyURL = URL(string: "https://cmux.com/privacy-policy") ?? ChiefInvite.url

    /// The alert asked before a send. `agreed` runs after the person agrees; Not Now keeps the
    /// draft in the composer and sends nothing.
    func alert(agreed: @escaping @MainActor () -> Void) -> UIAlertController {
        let alert = UIAlertController(title: Self.title, message: Self.message, preferredStyle: .alert)
        alert.view.accessibilityIdentifier = "chief.aiConsent"
        alert.addAction(UIAlertAction(title: Self.agreeTitle, style: .default) { [weak self] _ in
            self?.set(true)
            agreed()
        })
        alert.addAction(UIAlertAction(title: Self.privacyTitle, style: .default) { _ in
            UIApplication.shared.open(Self.privacyURL)
        })
        alert.addAction(UIAlertAction(title: Self.notNowTitle, style: .cancel))
        alert.preferredAction = alert.actions.first
        return alert
    }
}

/// A way to report a reply from Chief that is offensive or wrong. It opens a prefilled email to
/// cmux; with no Mail account on the device it opens the support page, which lists the same
/// address.
enum ChiefReport {
    static let address = "founders@cmux.com"
    static let supportURL = URL(string: "https://cmux.com/support") ?? ChiefInvite.url
    static let title = "Report a Response…"
    static let footer = "Report a reply that is offensive, harmful or wrong. cmux reads every report."

    static func mailURL(conversationID: String?) -> URL? {
        var parts = URLComponents()
        parts.scheme = "mailto"
        parts.path = address
        var body = "What was wrong with the response:\n\n"
        if let conversationID { body += "\n\nConversation: \(conversationID)" }
        parts.queryItems = [URLQueryItem(name: "subject", value: "Report a Chief response"), URLQueryItem(name: "body", value: body)]
        return parts.url
    }

    @MainActor
    static func open(conversationID: String?) {
        guard let mail = mailURL(conversationID: conversationID) else {
            UIApplication.shared.open(supportURL)
            return
        }
        UIApplication.shared.open(mail) { opened in
            if !opened { Task { @MainActor in UIApplication.shared.open(supportURL) } }
        }
    }
}
