@testable import CmuxNextCloudUI
import Foundation
import Testing

@Suite struct ClassicCloudWireGuardIdentityTests {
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
