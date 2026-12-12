#if os(iOS) && DEBUG  // The performance dashboard's server exists only in DEBUG and Demo builds of the iPhone app.
import Foundation
import Network
import Testing
@testable import CmuxMobileShell

/// The dashboard server's request guards (SECURITY.md, "The performance dashboard"). It took any
/// `Host`, so a page of another site that pointed its own name at the phone's address (DNS
/// rebinding) was same-origin with it: it could read the numbers and start the bench.
@Suite struct PerfServerGuardTests {
    @Test(arguments: ["192.168.1.20:17355", "100.101.102.103:17356", "10.0.0.4", "localhost:17355", "[fd7a:115c:a1e0::1]:17355",
                      "my-iphone:17355", "my-iphone.local:17355", "my-iphone.tail0000.ts.net:17355"])
    func aHostThatNamesThePhoneIsTaken(host: String) {
        #expect(PerfServer.isOwnName(host))
    }

    @Test(arguments: ["evil.example:17355", "evil.example", "192.168.1.20.evil.example:17355", "", ":17355", "[fd7a::1",
                      "[evil.example]:17355", "a b:17355", "evil.example\\@192.168.1.20:17355", "ts.net.evil.example"])
    func aHostThatNamesASiteIsRefused(host: String) {
        #expect(!PerfServer.isOwnName(host))
    }

    @Test func onlyPrivatePeersAreAnswered() {
        for address in ["10.1.2.3", "172.16.0.1", "172.31.255.1", "192.168.0.9", "100.64.0.1", "100.127.0.1", "127.0.0.1", "169.254.3.4"] {
            #expect(PerfServer.isPrivate(.hostPort(host: .ipv4(IPv4Address(address)!), port: 1)), "\(address)")
        }
        for address in ["8.8.8.8", "172.32.0.1", "100.128.0.1", "192.169.0.1", "11.0.0.1"] {
            #expect(!PerfServer.isPrivate(.hostPort(host: .ipv4(IPv4Address(address)!), port: 1)), "\(address)")
        }
        for address in ["::1", "fd7a:115c:a1e0::1", "fe80::1", "::ffff:192.168.1.2"] {
            #expect(PerfServer.isPrivate(.hostPort(host: .ipv6(IPv6Address(address)!), port: 1)), "\(address)")
        }
        for address in ["2001:4860:4860::8888", "::ffff:8.8.8.8"] {
            #expect(!PerfServer.isPrivate(.hostPort(host: .ipv6(IPv6Address(address)!), port: 1)), "\(address)")
        }
        #expect(!PerfServer.isPrivate(.hostPort(host: .name("evil.example", nil), port: 1)))
    }
}
#endif
