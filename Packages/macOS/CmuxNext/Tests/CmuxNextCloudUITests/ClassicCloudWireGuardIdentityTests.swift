@testable import CmuxNextCloudUI
import Foundation
import Testing

@Suite struct ClassicCloudWireGuardIdentityTests {
    @Test func independentTunnelsKeepStableDistinctPeers() {
        let identity = ClassicCloudWireGuardIdentity()
        let peer = identity.fingerprint(deviceID: "mac", machineID: "a")
        #expect(peer == ClassicCloudWireGuardIdentity().fingerprint(deviceID: "mac", machineID: "a"))
        #expect(peer != identity.fingerprint(deviceID: "mac", machineID: "b"))
        #expect(peer != identity.fingerprint(deviceID: "other", machineID: "a"))
    }

    @Test func enrollUsesClassicTerminalPurpose() async throws {
        let vms = CloudClassicVMs { args, _ in
            #expect(args["tunnel_purpose"] as? String == "terminal")
            return Data(#"{"clientConfig":"[Interface]"}"#.utf8)
        }
        _ = try await vms.enroll(publicKey: "pub", deviceID: "mac", deviceFingerprint: "peer", deviceName: "Mac")
    }

    @Test(arguments: ["", "PrivateKey = placeholder\n"])
    func fillsInterfaceOnly(_ placeholder: String) async throws {
        let identity = ClassicCloudWireGuardIdentity()
        let peer = "[Peer]\nPublicKey = peer"
        let config = try await identity.config(byFilling: "[Interface]\n\(placeholder)Address = 10.0.0.1\n\(peer)")
        #expect(config.hasPrefix("[Interface]\nPrivateKey = "))
        #expect(config.components(separatedBy: "PrivateKey").count == 2)
        #expect(!config.contains("placeholder"))
        #expect(config.hasSuffix("Address = 10.0.0.1\n" + peer))
    }

    @Test func rejectsMissingInterface() async {
        await #expect(throws: ClassicCloudWireGuardIdentity.ConfigurationError.self) {
            try await ClassicCloudWireGuardIdentity().config(byFilling: "[Peer]\nPublicKey = peer")
        }
    }
}
