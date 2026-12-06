import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Tailscale only (PROTOCOL.md "Tailscale-only links"): each way the tailnet can't carry a dial
/// has its own words, in the link's status-line fragment and its failure sentence, and each is
/// one the Fall Back to WireGuard switch acts on.
@Suite struct TailscaleOnlyCopyTests {
    let codes = [LinkError.tailscaleOffPhone, LinkError.tailscaleOffMac, LinkError.tailscaleUnreachable,
                 LinkError.tailscaleNoAnswer, LinkError.tailscaleUnsupported]

    @Test func eachTailscaleFailureHasItsOwnWords() {
        var reasons = Set<String>()
        var sentences = Set<String>()
        for code in codes {
            let error = LinkError(code: code, message: "\(code): raw text from the link")
            #expect(error.isTailscaleUnavailable)
            let sentence = error.errorDescription ?? ""
            #expect(!sentence.isEmpty)
            #expect(!sentence.contains("_"), "a code shows in \(sentence)")
            reasons.insert(LinkController.reason(error))
            sentences.insert(sentence)
        }
        #expect(reasons.count == codes.count)
        #expect(sentences.count == codes.count)
        #expect(LinkController.reason(LinkError(code: LinkError.tailscaleOffPhone, message: ""))
            == "Tailscale is off on this iPhone")
        #expect(LinkError(code: LinkError.tailscaleOffPhone, message: "").errorDescription?
            .contains("Open the Tailscale app") == true)
    }

    @Test func otherFailuresAreNotTailscaleOnes() {
        #expect(!LinkError(code: "offline", message: "").isTailscaleUnavailable)
        #expect(!LinkError(code: "timeout", message: "").isTailscaleUnavailable)
    }
}
