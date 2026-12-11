public import Foundation

/// Where the requests of a Cloud browser tab leave from (https://github.com/manaflow-ai/cmux/issues/76303,
/// https://github.com/manaflow-ai/cmux/issues/77330, plans/cmux-next/remote-localhost.md section 2.1). The
/// omnibar's egress switch, right before Annotate Page, shows the side the page on screen leaves from and swaps it.
///
/// The choice is the machine's, not one tab's. Pages egressing from this Mac (`.automatic` non-loopback and
/// `.local`) run in the user's local cmux browser profile store (`machineStore == nil`) so local cookies apply
/// without ever copying or exposing them to the Cloud VM. Pages egressing from the Cloud machine (`.automatic`
/// loopback and `.cloud`) stay isolated in the machine's derived Chromium store behind `RemoteLocalhostProxy`.
/// Switching egress updates or closes the derived listener and recreates the machine's tabs cleanly.
public enum CloudBrowserEgress: String, Sendable, CaseIterable, Equatable {
    /// The default: loopback names (`localhost`, `*.localhost`, `127.x`, `::1`) reach the Cloud machine's
    /// localhost, and every other host connects from this Mac.
    case automatic
    /// Every host leaves from the Cloud machine: a public site as much as its localhost.
    case cloud
    /// Every host leaves from this Mac, and localhost is this Mac's.
    case local

    /// Whether a request to `host` leaves from the Cloud machine.
    public func leavesFromCloud(host: String) -> Bool {
        switch self {
        case .automatic: LoopbackHost(host).isLoopback
        case .cloud: true
        case .local: false
        }
    }

    /// Whether the page at `url` leaves from the Cloud machine. A page with no host (a blank tab, a `file:` or
    /// `about:` page) leaves from neither: it shows the side the next public page would use.
    public func leavesFromCloud(url: URL?) -> Bool {
        leavesFromCloud(host: url?.host(percentEncoded: false) ?? "")
    }

    /// The choice a press of the switch makes while `url` shows: every host from the side the page does not leave
    /// from now.
    public func toggled(showing url: URL?) -> CloudBrowserEgress {
        leavesFromCloud(url: url) ? .local : .cloud
    }

    /// Whether the tab's localhost is this Mac's. Such a choice keeps its pages in a store of its own, so no
    /// cookie, cache or service worker of the Cloud machine's `localhost` ever applies to this Mac's, or the reverse.
    public var localhostIsThisMac: Bool { self == .local }

    /// The proxy route of a Cloud browser machine reached through `opener` with this choice.
    public func route(machineName: String, opener: any LoopbackTunnelOpening) -> RemoteLocalhostProxy.Route {
        switch self {
        case .automatic:
            // Its localhost pages are the Cloud machine's: they load public sites from this Mac, never its network.
            .init(machineName: machineName, opener: opener, reachesPrivateNetworks: false)
        case .cloud:
            .init(machineName: machineName, opener: opener, allowsDirectDestinations: false, tunnelsEveryHost: true)
        case .local:
            .init(machineName: machineName, opener: opener, loopbackFromThisMac: true)
        }
    }
}
