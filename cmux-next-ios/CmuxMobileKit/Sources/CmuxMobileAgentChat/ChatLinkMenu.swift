#if os(iOS)
import Foundation
import UIKit
import UniformTypeIdentifiers

/// A link's hold rows, the same in the chat and the Feed: Open Link, then Copy Link, which copies
/// its address. Their titles are the chat's strings, in every language the app ships.
@MainActor
public enum ChatLinkMenu {
    /// Where the titles are looked up: the chat's strings. A test reads one language's (its `.lproj`).
    public static var strings: Bundle = .module

    /// The rows for `url`; `open` is what Open Link does with it.
    public static func rows(_ url: URL, open: @escaping (URL) -> Void) -> [UIMenuElement] {
        [
            UIAction(title: String(localized: "mobile.agentChat.menu.openLink", defaultValue: "Open Link", bundle: strings),
                     image: UIImage(systemName: "arrow.up.right.square")) { _ in open(url) },
            UIAction(title: String(localized: "mobile.agentChat.menu.copyLink", defaultValue: "Copy Link", bundle: strings),
                     image: UIImage(systemName: "link")) { _ in copy(url) },
        ]
    }

    /// Puts `url` on `pasteboard` as a URL and as its address.
    public static func copy(_ url: URL, to pasteboard: UIPasteboard = .general) {
        pasteboard.items = [[UTType.url.identifier: url, UTType.plainText.identifier: url.absoluteString]]
    }
}
#endif
