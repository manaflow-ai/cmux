public import CmuxNextBrowserCore; public import CmuxNextWakeups
public import Foundation

/// The hooks that answer a tab's dynamic paths in the turn Chromium asks (``CEFTab/pageAnswersAtOnce``).
public struct PageAnswersAtOnce {
    /// Answers at once from what the page holds; nil from it asks on.
    public var ready: (@MainActor (URL) -> CEFPageResponse?)?
    /// Hands the request to a read that runs and answers off the main actor; nil from it asks on.
    public var detached: (@MainActor (URL, String?) -> (@Sendable () async -> CEFPageResponse)?)?

    public init() {}
}

extension CEFTab {
    /// Answers a dynamic path at once, in the turn Chromium asks, when it can; nil from it, or no
    /// answerer, asks ``pageResources``.
    public var readyPageResource: (@MainActor (URL) -> CEFPageResponse?)? {
        get { pageAnswersAtOnce.ready }
        set { pageAnswersAtOnce.ready = newValue }
    }

    /// Hands a dynamic path, in the turn Chromium asks, to a read that runs and answers off the
    /// main actor (the shim's respond takes its own lock), when it can; nil from it, or no
    /// answerer, asks ``pageResources``.
    public var detachedPageResource: (@MainActor (URL, String?) -> (@Sendable () async -> CEFPageResponse)?)? {
        get { pageAnswersAtOnce.detached }
        set { pageAnswersAtOnce.detached = newValue }
    }

    /// Sets ``pageResources`` to a page host's answerer (nil answers every dynamic path with a 404).
    public func answerPages(with resources: (@MainActor (URL, String?) async -> PageChromiumResponse)?) {
        guard let resources else {
            pageResources = nil
            return
        }
        pageResources = { url, range in CEFPageResponse(await resources(url, range)) }
    }

    /// Sets ``detachedPageResource`` to a page host's off-main reads (nil: none).
    public func answerDetached(with hook: (@MainActor (URL, String?) -> (@Sendable () async -> PageChromiumResponse)?)?) {
        guard let hook else {
            detachedPageResource = nil
            return
        }
        detachedPageResource = { url, range in hook(url, range).map(CEFPageResponse.detached) }
    }
}
