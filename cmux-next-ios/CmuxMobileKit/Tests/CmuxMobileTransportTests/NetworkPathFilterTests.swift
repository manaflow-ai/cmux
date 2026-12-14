import Testing
@testable import CmuxMobileTransport

@Suite struct NetworkPathFilterTests {
    @Test func firstPathIsTheStartNotAChange() {
        var filter = NetworkPathFilter()
        #expect(filter.update(satisfied: true, signature: "en0 via 192.168.1.1") == nil)
        #expect(filter.update(satisfied: true, signature: "en0 via 192.168.1.1") == nil)
    }

    @Test func wifiToCellularAndAnotherWifiAreChanges() {
        var filter = NetworkPathFilter()
        _ = filter.update(satisfied: true, signature: "en0 via 192.168.1.1")
        #expect(filter.update(satisfied: true, signature: "pdp_ip0 via ") == .changed("pdp_ip0 via "))
        #expect(filter.update(satisfied: true, signature: "en0 via 10.0.0.1") == .changed("en0 via 10.0.0.1"))
    }

    @Test func launchWithNoNetworkIsLostThenChangedWhenItComes() {
        var filter = NetworkPathFilter()
        #expect(filter.update(satisfied: false, signature: "") == .lost)
        #expect(filter.update(satisfied: false, signature: "") == nil)
        #expect(filter.update(satisfied: true, signature: "en0 via 192.168.1.1") == .changed("en0 via 192.168.1.1"))
    }

    @Test func airplaneModeIsLostThenChangedOnReturn() {
        var filter = NetworkPathFilter()
        _ = filter.update(satisfied: true, signature: "en0 via 192.168.1.1")
        #expect(filter.update(satisfied: false, signature: "") == .lost)
        #expect(filter.update(satisfied: false, signature: "") == nil)
        // Back on the same Wi-Fi: still a change (the old sockets are gone).
        #expect(filter.update(satisfied: true, signature: "en0 via 192.168.1.1") == .changed("en0 via 192.168.1.1"))
    }

    // MARK: Tunnels (a VPN applying its settings is no new network)

    private typealias Interface = NetworkPathMonitor.PathInterface
    private static let cell = Interface(name: "pdp_ip0", carriesTheRoute: true)
    private static let wifi = Interface(name: "en0", carriesTheRoute: true)
    private static let tailscale = Interface(name: "utun11", carriesTheRoute: false)
    private static let carrierTunnel = Interface(name: "ipsec3", carriesTheRoute: false)

    private func signature(_ interfaces: [Interface], _ gateways: [String] = []) -> String {
        NetworkPathMonitor.signature(interfaces: interfaces, gateways: gateways)
    }

    /// The sequence a phone on cellular saw on 2026-12-10 each time Tailscale applied its
    /// settings (1,005 times in 4.4 hours): `utun11` loses its addresses and leaves the list,
    /// then returns. The route out (cellular) never changed, so the link is left alone.
    @Test func aSplitTunnelLeavingAndReturningIsNotANetworkChange() {
        var filter = NetworkPathFilter()
        let withTunnel = signature([Self.cell, Self.carrierTunnel, Self.tailscale])
        let withoutTunnel = signature([Self.cell, Self.carrierTunnel])
        #expect(withTunnel == withoutTunnel)
        #expect(filter.update(satisfied: true, signature: withTunnel) == nil)
        for _ in 0..<50 {
            #expect(filter.update(satisfied: true, signature: withoutTunnel) == nil)
            #expect(filter.update(satisfied: true, signature: withTunnel) == nil)
        }
    }

    @Test func aTunnelTurnedOnOrOffOnWifiIsNotANetworkChange() {
        var filter = NetworkPathFilter()
        _ = filter.update(satisfied: true, signature: signature([Self.wifi, Self.cell], ["192.168.1.254"]))
        #expect(filter.update(satisfied: true, signature: signature([Self.wifi, Self.cell, Self.tailscale], ["192.168.1.254"])) == nil)
        #expect(filter.update(satisfied: true, signature: signature([Self.wifi, Self.cell], ["192.168.1.254"])) == nil)
    }

    @Test func aRealNetworkChangeUnderATunnelIsStillAChange() {
        var filter = NetworkPathFilter()
        _ = filter.update(satisfied: true, signature: signature([Self.wifi, Self.cell, Self.tailscale], ["192.168.1.254"]))
        // Wi-Fi drops: cellular carries the route, the tunnel is still up.
        let onCell = signature([Self.cell, Self.tailscale])
        #expect(filter.update(satisfied: true, signature: onCell) == .changed(onCell))
        // Another Wi-Fi: same interface, new gateway.
        let otherWifi = signature([Self.wifi, Self.cell, Self.tailscale], ["10.0.0.1"])
        #expect(filter.update(satisfied: true, signature: otherWifi) == .changed(otherWifi))
    }

    /// A full-tunnel VPN is the route out: turning it on or off moves every socket.
    @Test func aTunnelThatIsTheDefaultRouteIsAChange() {
        var filter = NetworkPathFilter()
        _ = filter.update(satisfied: true, signature: signature([Self.wifi, Self.cell], ["192.168.1.254"]))
        let through = signature([Self.tailscale, Self.wifi, Self.cell], ["192.168.1.254"])
        #expect(through.hasSuffix(" vpn"))
        #expect(filter.update(satisfied: true, signature: through) == .changed(through))
        let direct = signature([Self.wifi, Self.cell], ["192.168.1.254"])
        #expect(filter.update(satisfied: true, signature: direct) == .changed(direct))
    }

    /// The description still starts with the preferred carrier, which `networkKind` reads.
    @Test func theSignatureStartsWithThePreferredCarrier() {
        #expect(signature([Self.tailscale, Self.cell]).hasPrefix("pdp_ip0 via"))
        #expect(signature([Self.wifi, Self.tailscale, Self.cell], ["192.168.1.254"]) == "en0,pdp_ip0 via 192.168.1.254")
    }
}
