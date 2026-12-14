import Foundation
import Testing
@testable import CmuxNextRemoteLocalhost

/// What the Cloud browser's page says when a tunnel through the Cloud v2 bridge's proxy does not open.
///
/// The page said "cmux is not connected to Cloud" for every cause: a proxy process that had ended, a port nothing
/// listens on, and a machine that did not answer. The proxy now names the cause (`X-Cmux-Reason`), and a proxy
/// that is not running is its own failure.
nonisolated struct CloudProxyRefusalTests {
    private func head(_ status: String, reason: String? = nil) -> Data {
        Data("HTTP/1.1 \(status)\r\n\(reason.map { "X-Cmux-Reason: \($0)\r\n" } ?? "")Connection: close\r\nContent-Length: 0\r\n\r\n".utf8)
    }

    @Test func aPortNothingListensOnIsRefused() {
        #expect(CloudProxyLoopbackOpener.refusal(head("502 Bad Gateway", reason: "refused")) == .refused)
    }

    @Test func aMachineThatDidNotAnswerIsUnavailable() {
        #expect(CloudProxyLoopbackOpener.refusal(head("502 Bad Gateway", reason: "unreachable")) == .unavailable("Cloud machine did not answer"))
    }

    @Test func theMachinesOwnRefusalsOfAHostEachHaveACause() {
        #expect(CloudProxyLoopbackOpener.refusal(head("403 Forbidden", reason: "unsupported")) == .unsupported)
        #expect(CloudProxyLoopbackOpener.refusal(head("502 Bad Gateway", reason: "forbidden")) == .portNotAllowed)
        #expect(CloudProxyLoopbackOpener.refusal(head("502 Bad Gateway", reason: "not-found")) == .other("The machine found no address for that name"))
    }

    @Test func anAnswerWithoutAReasonAndAnOpenTunnelAreNotRefusals() {
        #expect(CloudProxyLoopbackOpener.refusal(head("502 Bad Gateway")) == nil)
        #expect(CloudProxyLoopbackOpener.refusal(head("407 Proxy Authentication Required")) == nil)
        #expect(CloudProxyLoopbackOpener.refusal(head("200 Connection Established", reason: "refused")) == nil)
    }

    @Test func eachCauseHasItsOwnWords() {
        let page = { (failure: LoopbackTunnelFailure) in
            ProxyErrorPage(host: "localhost", port: 3000, machine: "Cloud", failure: failure).detail
        }
        let refused = page(.refused)
        let unavailable = page(.unavailable("x"))
        let linkDown = page(.linkDown)
        #expect(Set([refused, unavailable, linkDown]).count == 3)
        #expect(!linkDown.isEmpty)
    }

    /// The app retries by itself: a page for a machine that comes back reloads on its own, so the person never has to.
    @Test func aPageForAMachineThatComesBackReloadsByItself() {
        let html = { (failure: LoopbackTunnelFailure) in
            String(decoding: ProxyErrorPage(host: "localhost", port: 3000, machine: "Cloud", failure: failure).response(), as: UTF8.self)
        }
        #expect(html(.unavailable("x")).contains("http-equiv=\"refresh\""))
        #expect(html(.linkDown).contains("http-equiv=\"refresh\""))
        #expect(!html(.refused).contains("http-equiv=\"refresh\""), "a refusal stays until the person changes something")
        #expect(!ProxyErrorPage(host: "localhost", port: 3000, machine: "Cloud", failure: .unavailable("x")).detail.lowercased().contains("; reload"))
    }

    @Test func aProxyThatIsNotRunningIsLinkDownNotAMachineThatIsGone() async {
        // Port 1 on loopback: nothing listens, as after the bridge's proxy process ended.
        let opener = CloudProxyLoopbackOpener(proxyPort: 1, credential: ProxyCredential(username: "v2.m_1", password: "s"))
        var failure: LoopbackTunnelFailure?
        do {
            _ = try await opener.openTunnel(host: "localhost", port: 3000)
        } catch {
            failure = error as LoopbackTunnelFailure
        }
        #expect(failure == .linkDown)
    }
}
