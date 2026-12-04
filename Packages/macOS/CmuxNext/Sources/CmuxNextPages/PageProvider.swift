public import CmuxNextSettings
public import Foundation

/// The owner side of one or more page namespaces: a relay to the daemon (`cmux.history.*` ->
/// `history.*` v2 ops) or the app's native UI ops. Providers never see a call the page's
/// descriptor does not admit; params arrive without an `origin` (the context has it).
@MainActor
public protocol PageProvider: AnyObject {
    var eventsAfterSubscribeReply: Bool { get }
    /// Answers one call or throws ``PageError``.
    func call(_ op: String, params: JSONValue, context: PageCallContext) async throws -> JSONValue
    /// Starts an event stream with the page's `filter` (an object, possibly empty); `onEvent` runs
    /// on the main actor for each event, in order.
    func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription

    func eventDeliveryDropped(stream: String, data: JSONValue, publicationID: UInt64?)
    var eventDeliveryID: UInt64? { get }
    /// Whether each event of `stream` is the whole newest state, so a hidden page needs only the last one: it waits
    /// while the page is hidden and goes when the page shows (``PageRouter/holdsPushes``). False (the default) for
    /// a stream whose events each matter (an appended row, a delta, a one-time signal).
    func keepsNewestOnly(stream: String) -> Bool
    /// Ends page-owned resources (for example app mounts) when the page closes
    /// or is rebound.
    func pageDidClose()
}

public extension PageProvider {
    var eventsAfterSubscribeReply: Bool { false }

    func subscribe(_ stream: String, filter: JSONValue, context: PageCallContext,
                   onEvent: @escaping @MainActor (JSONValue) -> Void) async throws -> PageSubscription {
        throw PageError.unknownOp(stream)
    }

    var eventDeliveryID: UInt64? { nil }
    func keepsNewestOnly(stream: String) -> Bool { false }
    func eventDeliveryDropped(stream: String, data: JSONValue) {}
    func eventDeliveryDropped(stream: String, data: JSONValue, publicationID: UInt64?) {}
    func pageDidClose() {}
}
