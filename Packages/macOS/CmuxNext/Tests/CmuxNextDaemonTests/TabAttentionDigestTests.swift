import CryptoKit
import Foundation
import Testing
import CmuxNextDaemon

@Suite struct TabAttentionDigestTests {
    @Test func machineDigestMatchesLowercaseSHA256PrefixAndLocatesDaemon() {
        for sample in ["", "local", "cmux-mini.local", "host-🚀-42"] {
            let expected = SHA256.hash(data: Data(sample.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
            let actual = TabAttention.machineDigest(sample)
            #expect(actual == expected)
            #expect(actual.count == 16)
        }

        let requestID = String(repeating: "a", count: 32)
        let digest = TabAttention.machineDigest("studio-mac")
        let located = TabAttention.locate("\(digest)/\(requestID)/tab-7", in: ["local", "studio-mac"], machineID: { $0 })
        #expect(located?.daemon == "studio-mac")
        #expect(located?.tab == "tab-7")
        #expect(located?.requestID == requestID)
    }
}
