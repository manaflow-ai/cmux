import Foundation

extension CEFTab {
    public typealias DetachedPageResource = @MainActor (URL, String?) -> (@Sendable () async -> CEFPageResponse)?

    /// Each tab's ``detachedPageResource``, kept beside the tab (its file is past its line budget);
    /// ``clearPageHooks()`` drops the tab's entry.
    private static var detachedHooks: [ObjectIdentifier: DetachedPageResource] = [:]

    /// Hands a dynamic path, in the turn Chromium asks, to a read that runs and answers off the
    /// main actor, when it can; nil from it, or no answerer, asks ``pageResources``.
    public var detachedPageResource: DetachedPageResource? {
        get { Self.detachedHooks[ObjectIdentifier(self)] }
        set { Self.detachedHooks[ObjectIdentifier(self)] = newValue }
    }
}
