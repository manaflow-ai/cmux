#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif
import CmuxTelemetryUplink
import Foundation
#if canImport(Network)
import Network
import os
#endif

/// What the device's network did, reduced to what matters to a live link.
public enum NetworkPathEvent: Equatable, Sendable {
    /// A usable network that differs from the last one: another interface
    /// (Wi-Fi to cellular), another Wi-Fi (a new gateway), or back from no
    /// network. The value describes the new path (for logs).
    case changed(String)
    /// No usable network (airplane mode, out of coverage).
    case lost
}

/// Turns raw path updates into ``NetworkPathEvent``s. A usable first update
/// is the starting point, not a change; an unusable one is `.lost` (a launch
/// with no network says so, CMUX-49). Repeats of the same path are dropped.
public struct NetworkPathFilter: Sendable {
    private var last: String?
    private var started = false
    private var down = false

    public init() {}

    /// The event for one update: whether the path is usable, and a
    /// description that differs whenever the route out does.
    public mutating func update(satisfied: Bool, signature: String) -> NetworkPathEvent? {
        defer { started = true }
        guard satisfied else {
            if down { return nil }
            down = true
            return .lost
        }
        let wasDown = down
        let previous = last
        down = false
        last = signature
        guard started, wasDown || previous != signature else { return nil }
        return .changed(signature)
    }
}

#if canImport(Network)
/// Watches the device's network with `NWPathMonitor`.
public final class NetworkPathMonitor: @unchecked Sendable {
    public let events: AsyncStream<NetworkPathEvent>
    private let monitor = NWPathMonitor()

    public init() {
        let (events, continuation) = AsyncStream.makeStream(of: NetworkPathEvent.self, bufferingPolicy: .bufferingNewest(8))
        self.events = events
        // Updates arrive on this one serial queue, so the filter needs no lock.
        let state = FilterBox()
        monitor.pathUpdateHandler = { path in
            #if canImport(CmuxMobileLinkFFI)
            // The next WireGuard dial picks its ultra mode with it (Rust `ultra_for_dial`).
            setCellularPath(cellular: path.usesInterfaceType(.cellular))
            #endif
            Self.timeline(path, last: &state.timelineWord)
            Self.constrained.withLock { $0 = path.isConstrained }
            let signature = Self.signature(path)
            if let event = state.filter.update(satisfied: path.status == .satisfied, signature: signature) {
                continuation.yield(event)
            } else {
                // A tunnel that came, went or was set up again (a VPN applying its settings) is no
                // new network. Said once per distinct list, so a log pull shows what was left alone.
                let all = path.availableInterfaces.map(\.name).joined(separator: ",")
                if state.lastIgnored != all {
                    state.lastIgnored = all
                    Self.log.notice("path update left alone: interfaces=\(all, privacy: .public) route=\(signature, privacy: .public)")
                }
            }
        }
        let monitor = monitor
        continuation.onTermination = { _ in monitor.cancel() }
        monitor.start(queue: DispatchQueue(label: "dev.cmux.mobile.network-path"))
    }

    deinit {
        monitor.cancel()
    }

    /// The network is in Low Data Mode (`NWPath.isConstrained`), as the last path update said;
    /// false before the first. Background reads (the agent chat's older pages kept ahead) wait while it is.
    public static var isConstrained: Bool { constrained.withLock { $0 } }
    private static let constrained = OSAllocatedUnfairLock(initialState: false)

    /// The phone's network on the session timeline, when it changes: the kind (Wi-Fi, cellular), whether a VPN
    /// carries it (a `utun`/`ipsec`/`ppp` interface first in line, or the path's "other" type), and the
    /// system's expensive and constrained flags. No interface name, address or gateway.
    static func timeline(_ path: NWPath, last: inout String) {
        let satisfied = path.status == .satisfied
        let network: TimelineWord = !satisfied ? "none"
            : path.usesInterfaceType(.wifi) ? "wifi"
            : path.usesInterfaceType(.cellular) ? "cellular"
            : path.usesInterfaceType(.wiredEthernet) ? "wired" : "other"
        let tunnel = path.availableInterfaces.first.map { face in
            ["utun", "ipsec", "ppp", "tap", "tun"].contains { face.name.hasPrefix($0) }
        } ?? false
        let vpn = satisfied && (tunnel || path.usesInterfaceType(.other))
        // Kept for the link's bandwidth windows, which name the network they travelled on.
        LinkNetworkWords.shared.set(network: network, vpn: vpn, expensive: path.isExpensive, constrained: path.isConstrained)
        guard SessionTimeline.shared.isOn else { return }
        let word = "\(network.value) \(vpn) \(path.isExpensive) \(path.isConstrained) \(path.availableInterfaces.count)"
        guard word != last else { return }
        let first = last.isEmpty
        last = word
        SessionTimeline.shared.emit(.net, first ? "path" : "path_changed", codes: ["network": network],
                                    numbers: ["count": Double(path.availableInterfaces.count)],
                                    flags: ["vpn": vpn, "expensive": path.isExpensive, "constrained": path.isConstrained, "ok": satisfied])
    }

    /// The route out: the interfaces that carry traffic to the internet, in
    /// order of preference, and their gateways. A new Wi-Fi network keeps the
    /// interface (`en0`) but changes the gateway.
    static func signature(_ path: NWPath) -> String {
        signature(
            interfaces: path.availableInterfaces.map { PathInterface(name: $0.name, carriesTheRoute: Self.carriesTheRoute($0.type)) },
            gateways: path.gateways.map { "\($0)" })
    }

    /// Wi-Fi, cellular and wired interfaces carry the route out. A tunnel
    /// (`utun`, `ipsec`: type `.other`) rides on one of them, and loopback goes nowhere.
    static func carriesTheRoute(_ type: NWInterface.InterfaceType) -> Bool {
        switch type {
        case .wifi, .cellular, .wiredEthernet: true
        case .other, .loopback: false
        @unknown default: false
        }
    }

    private static let log = Logger(subsystem: "dev.cmux.mobile", category: "connectivity")
}

private final class FilterBox: @unchecked Sendable {
    var filter = NetworkPathFilter()
    var lastIgnored: String?
    /// What the session timeline last said of the path (``NetworkPathMonitor/timeline(_:last:)``).
    var timelineWord = ""
}
#endif

#if !canImport(Network)
/// Where `Network` is absent (the Linux build) there is no path monitor, only the
/// signature it reduces a path to, so its tests run there too.
enum NetworkPathMonitor {}
#endif

extension NetworkPathMonitor {
    /// One available interface, reduced to what the signature needs.
    struct PathInterface: Equatable, Sendable {
        var name: String
        var carriesTheRoute: Bool
    }

    /// The signature of a list of available interfaces and gateways.
    ///
    /// Tunnels are left out: a VPN that is not the default route (Tailscale's
    /// split tunnel) drops out of the list and returns each time it applies its
    /// settings, which on a busy tailnet is every few seconds, and the route
    /// out did not change (2026-12-10: 1,005 times in 4.4 hours on one phone,
    /// each one redialing signaling, presence and discovery). A tunnel that IS
    /// the preferred interface (a full-tunnel VPN) is the route out, so its
    /// coming and going still changes the signature (the ` vpn` mark).
    static func signature(interfaces: [PathInterface], gateways: [String]) -> String {
        let carriers = interfaces.filter(\.carriesTheRoute).map(\.name).joined(separator: ",")
        let throughTunnel = interfaces.first.map { !$0.carriesTheRoute } ?? false
        return "\(carriers) via \(gateways.joined(separator: ","))" + (throughTunnel ? " vpn" : "")
    }
}
