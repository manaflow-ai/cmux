public import CmuxNextDaemon
import Foundation

extension CloudLinkChange {
    /// The link change in a local daemon event, or nil.
    ///
    /// Runs on the main actor for every daemon side event, so the name is checked on the decoded
    /// value first: only a `cmux.cloud.link.changed` event (a small flat payload) is re-encoded.
    /// Re-encoding every `cmux/cloud` app server event's whole payload held the main thread past
    /// 2 s (hang-watch 9d86377841).
    public init?(_ event: DaemonEvent) {
        guard let event = AppServerEvent(event), event.name == Self.eventName, event.app == CloudLinkKey.app,
              let line = try? JSONEncoder().encode(event.payload), let change = Self.parse(appServerEvent: line) else { return nil }
        self = change
    }
}
