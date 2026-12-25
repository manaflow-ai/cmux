public import Foundation

/// A page's dynamic source that can answer some requests at once, from what it already holds, in
/// the turn the request arrives: a script the document loads at its start (an agent chat's copy,
/// `__snapshot/chat.js`) then waits on no main-actor task queued behind a busy launch. Nil sends
/// the request the usual way (``PageDynamicResourceSource``). Chromium pages only.
@MainActor
public protocol PageReadyResourceSource: AnyObject {
    func readyResource(for request: PageResourceRequest) -> PageResource?
}

/// A page's dynamic source that answers some requests off the main actor: asked in the turn the
/// request arrives, it gives a read that runs and answers on its own, never waiting on the main
/// thread again (a `<video>`'s byte ranges: each one waited on two more main-thread turns, and a
/// busy main thread held a local video's first frame for seconds). Nil sends the request the
/// usual way. Chromium pages only.
@MainActor
public protocol PageDetachedResourceSource: AnyObject {
    func detachedResource(for request: PageResourceRequest, range: String?) -> (@Sendable () async -> PageRangedResource?)?
}
