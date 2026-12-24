package import CmuxNextKeys

extension KeyRequests {
    /// Posts each new request's banner on `notifier` and withdraws it when the request ends. Answers self.
    package func postBanners(on notifier: DesktopNotifier) -> KeyRequests {
        onAdded = { [weak notifier] request in
            notifier?.post(id: Self.bannerPrefix + request.id, title: request.bannerTitle, body: request.bannerBody, surface: nil,
                           workspace: nil, defaultSound: true)
        }
        onEnded = { [weak notifier] id in notifier?.withdraw([Self.bannerPrefix + id]) }
        return self
    }
}
