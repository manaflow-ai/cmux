public import Foundation

/// Builds `view-source:` URLs and intercepts Chromium's View Page Source and
/// View Frame Source context-menu commands.
///
/// Chromium's `WebContentsImpl::ViewSource` creates a detached `WebContents`
/// and calls `Browser::AddNewContents` directly into the hidden Chromium tab
/// strip without going through `OnBeforePopup` or `OnOpenURLFromTab`, so cmux
/// never adopts the tab. Cancelling Chromium's menu callback and asking the
/// host to open `view-source:<url>` in a new foreground tab matches Chrome and
/// `devtools.viewPageSource`.
public nonisolated struct BrowserViewSource {
    public nonisolated init() {}
    /// Chromium's `IDC_VIEW_SOURCE` (`chrome/app/chrome_command_ids.h`).
    public static let viewPageSourceCommandID = 35002
    /// Chromium's `IDC_CONTENT_CONTEXT_VIEWFRAMESOURCE` (`chrome/app/chrome_command_ids.h`).
    public static let viewFrameSourceCommandID = 50181

    /// What `CEFRuntime.showContextMenu` does when the user picks or dismisses a row.
    public enum ContextMenuAction: Equatable, Sendable {
        /// Cancel Chromium's menu callback (`-1`) and open `url` in a new foreground tab.
        case openViewSource(URL)
        /// Forward the chosen command id (or `nil` on dismiss) back to Chromium.
        case forwardToChromium(Int?)
    }

    /// Canonical `view-source:` URL for `url`, without double-prefixing a URL
    /// that already uses the `view-source:` scheme.
    public static func url(for url: URL) -> URL? {
        let text = url.absoluteString
        guard !text.isEmpty else { return nil }
        if url.scheme?.lowercased() == "view-source" {
            let suffix = text.dropFirst("view-source:".count)
            guard !suffix.isEmpty else { return nil }
            return URL(string: "view-source:\(suffix)") ?? url
        }
        return URL(string: "view-source:\(text)")
    }

    /// The `view-source:` URL to open for a Chromium context-menu `commandID`,
    /// or `nil` when `commandID` is not a view-source command or has no URL.
    public static func contextMenuURL(commandID: Int, target: BrowserContextMenuTarget, pageURL: URL?) -> URL? {
        switch commandID {
        case viewPageSourceCommandID:
            (target.pageURL ?? pageURL).flatMap(url(for:))
        case viewFrameSourceCommandID:
            (target.frameURL ?? target.pageURL ?? pageURL).flatMap(url(for:))
        default:
            nil
        }
    }

    /// Decides whether a Chromium context-menu choice opens a `view-source:`
    /// tab through the host or forwards to Chromium.
    public static func contextMenuAction(
        for commandID: Int?,
        target: BrowserContextMenuTarget,
        pageURL: URL?,
        canOpenInHost: Bool
    ) -> ContextMenuAction {
        guard canOpenInHost,
              let commandID,
              let source = contextMenuURL(commandID: commandID, target: target, pageURL: pageURL)
        else {
            return .forwardToChromium(commandID)
        }
        return .openViewSource(source)
    }
}
