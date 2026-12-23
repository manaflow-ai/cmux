#if canImport(UIKit)
import CmuxMobileSupport
import Observation
import SwiftUI
import UIKit

/// "Send photo?" over the conversation's composer: ``RecentPhotoMonitor``'s offer as the shared chip, at
/// the composer's leading side. The transcript keeps room for it (``ConversationViewController/recentPhotoReserve``),
/// so it never covers the newest message.
@MainActor
final class ConversationRecentPhotoOffer {
    private let monitor: RecentPhotoMonitor
    private let host = UIHostingController(rootView: AnyView(EmptyView()))
    private weak var controller: ConversationViewController?
    private var bottom: NSLayoutConstraint?
    private var token: UUID?
    private var shown: RecentPhotoMonitor.Suggestion?

    var reserve: CGFloat { shown == nil ? 0 : RecentPhotoChipMetrics.height + RecentPhotoChipMetrics.gap }

    init(controller: ConversationViewController, monitor: RecentPhotoMonitor = .shared) {
        self.controller = controller
        self.monitor = monitor
        host.view.backgroundColor = .clear
        host.sizingOptions = .intrinsicContentSize
        host.safeAreaRegions = []
        host.view.isHidden = true
        host.view.translatesAutoresizingMaskIntoConstraints = false
        controller.addChild(host)
        controller.view.insertSubview(host.view, belowSubview: controller.composerContainer)
        host.didMove(toParent: controller)
        // The composer's field starts 4 pt into its container.
        let bottom = host.view.bottomAnchor.constraint(equalTo: controller.composerContainer.topAnchor, constant: 4 - RecentPhotoChipMetrics.gap)
        self.bottom = bottom
        NSLayoutConstraint.activate([
            bottom,
            // Inside the safe area: an iPhone Duo's vertical system bar is on one side.
            host.view.leadingAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.leadingAnchor, constant: 16),
            host.view.trailingAnchor.constraint(lessThanOrEqualTo: controller.view.safeAreaLayoutGuide.trailingAnchor, constant: -16),
        ])
    }

    /// The conversation is on screen.
    func begin() {
        guard token == nil else { return }
        token = monitor.begin()
        follow()
    }

    func end() {
        guard let token else { return }
        self.token = nil
        monitor.end(token)
        show(nil)
    }

    /// Keeps clear of what else sits over the composer (the translation indicator's room).
    func place(above room: CGFloat) { bottom?.constant = 4 - RecentPhotoChipMetrics.gap - room }

    private func follow() {
        guard token != nil else { return }
        let suggestion = withObservationTracking { monitor.suggestion } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        show(suggestion)
    }

    private func show(_ suggestion: RecentPhotoMonitor.Suggestion?) {
        guard suggestion != shown, let controller else { return }
        let wasShown = shown != nil
        shown = suggestion
        if let suggestion {
            host.rootView = AnyView(RecentPhotoChip(
                suggestion: suggestion,
                title: String(localized: "conversation.recentPhoto.title", defaultValue: "Send photo?", bundle: .module),
                dismissLabel: String(localized: "conversation.recentPhoto.dismiss", defaultValue: "Dismiss photo suggestion", bundle: .module),
                attach: { [weak self] in self?.attach() }, dismiss: { [weak self] in self?.monitor.dismiss() }
            ))
            host.view.isHidden = false
            if !wasShown { host.view.alpha = 0 }
        }
        controller.view.setNeedsLayout()
        controller.animateAlongsideKeyboard {
            self.host.view.alpha = suggestion == nil ? 0 : 1
            controller.view.layoutIfNeeded()
        } completion: { _ in
            guard self.shown == nil else { return }
            self.host.view.isHidden = true
            self.host.rootView = AnyView(EmptyView())
        }
    }

    /// The photo joins the draft as a pasted or picked one does. Its bytes are first read here.
    private func attach() {
        guard let photo = monitor.take() else { return }
        Task { @MainActor [weak controller, monitor] in
            guard let data = await monitor.imageData(for: photo), let image = UIImage(data: data) else { return }
            let isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47])
            controller?.composer.addAttachment(ComposerAttachment(image: image, data: data, mimeType: isPNG ? "image/png" : "image/jpeg"))
        }
    }
}

extension ConversationViewController {
    /// Room the chip takes over the composer (added to the transcript's bottom inset).
    var recentPhotoReserve: CGFloat { recentPhotoOffer?.reserve ?? 0 }

    func installRecentPhotoOffer() {
        guard options.suggestsRecentPhoto else { return }
        recentPhotoOffer = ConversationRecentPhotoOffer(controller: self)
    }
}
#endif
