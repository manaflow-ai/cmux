import Foundation

extension PageWebView {
    /// Sets the hooks that answer `page`'s requests without a main-actor task: what the source holds
    /// ready (``readyChromiumResource(_:)``) and what it reads off the main actor
    /// (``detachedChromiumResource(_:range:)``).
    func answerAtOnce(on page: any PageChromiumPage) {
        page.readyResources = { [weak self] url in self?.readyChromiumResource(url) }
        page.detachedResources = { [weak self] url, range in self?.detachedChromiumResource(url, range: range) }
    }

    /// The page's off-main read for `url`, when its dynamic source has one
    /// (``PageDetachedResourceSource``); nil asks ``chromiumResource(_:range:)``.
    func detachedChromiumResource(_ url: URL, range: String?) -> (@Sendable () async -> PageChromiumResponse)? {
        guard let detached = dynamicResources as? any PageDetachedResourceSource,
              let request = PageSchemeHandler.dynamicRequest(for: url, page: descriptor) else { return nil }
        return PageSchemeHandler.detachedResponse(to: request, range: range, source: detached)
    }
}
