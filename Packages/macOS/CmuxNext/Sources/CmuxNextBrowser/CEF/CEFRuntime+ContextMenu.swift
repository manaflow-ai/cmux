import AppKit
import Foundation

extension CEFRuntime {
    /// Chromium's page menu, as Chrome shows it. A tab with a host gets the
    /// model with its link, image and selection rows marked with the cmux
    /// action that runs for them (``BrowserContextMenuItem/withHitActions(_:for:)``;
    /// the host shows Chrome's row and runs that action, the same in both
    /// engines) and with the link's text, which Chromium does not report.
    /// A tab without a host shows Chromium's own model, without the rows that
    /// would open a Chromium window.
    func showContextMenu(browser: Int32, token: Int32, x: Int, y: Int, itemsJSON: String, paramsJSON: String) {
        guard let tab = tabsByBrowser[browser] else {
            shim?.contextMenuDone(token, -1, 0)
            return
        }
        let all = extensionStores.withRowIcons(BrowserContextMenuItem.decodeList(itemsJSON), profile: tab.profileID)
        let target = BrowserContextMenuTarget.chromium(paramsJSON)
        let location = CGPoint(x: x, y: y)
        let done: (Int?) -> Void = { [weak self] id in self?.shim?.contextMenuDone(token, Int32(id ?? -1), 0) }
        guard tab.delegate != nil else {
            let request = BrowserContextMenuRequest(items: BrowserContextMenuItem.withoutChromiumWindowRows(all), target: target,
                                                    location: location, completion: done)
            return tab.host.contextMenus.present(request, in: tab.contentView)
        }
        let emit: (BrowserContextMenuTarget) -> Void = { [weak tab] target in
            guard let tab else { return done(nil) }
            tab.emit(.contextMenu(BrowserContextMenuRequest(
                items: BrowserContextMenuItem.withHitActions(all, for: target), target: target, location: location,
                completion: done
            )))
        }
        guard let link = target.linkURL else { return emit(target) }
        Task { @MainActor [weak tab] in
            var target = target
            if let tab { target.linkText = await CEFLinkText.text(for: link, in: tab) }
            emit(target)
        }
    }
}
