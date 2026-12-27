import Testing
@testable import CmuxNextAgentPane

@Suite struct AcpmuxPeerListPausedCloudTests {
    @Test func parsesPausedCloudV3MetadataAndExcludesNonCloudOfflinePeers() {
        let payload: [String: Any] = [
            "peers": [
                [
                    "name": "cloud-dev",
                    "url": "ssh://cloud-dev",
                    "connected": false,
                    "state": "offline",
                    "link": "paused",
                    "leased": true,
                    "cloudRegistryId": "vm_dev123",
                ],
                [
                    "name": "cloud-ws",
                    "url": "ws://127.0.0.1:41001",
                    "connected": false,
                    "state": "paused",
                    "leased": true,
                ],
                [
                    "name": "offline-mac",
                    "url": "ssh://offline-mac",
                    "connected": false,
                    "state": "offline",
                    "link": "offline",
                ],
                [
                    "name": "plain-paused",
                    "url": "ssh://plain-paused",
                    "connected": false,
                    "state": "paused",
                ],
                [
                    "name": "connected-box",
                    "url": "ssh://connected-box",
                    "connected": true,
                    "state": "connected",
                    "link": "connected",
                ],
            ]
        ]

        let peers = AcpmuxPeerList.peers(payload)
        #expect(peers.count == 5)

        let byName = Dictionary(uniqueKeysWithValues: peers.map { ($0.name, $0) })
        #expect(byName["cloud-dev"]?.isPausedCloudPeer == true)
        #expect(byName["cloud-dev"]?.cloudRegistryID == "vm_dev123")
        #expect(byName["cloud-dev"]?.leased == true)
        #expect(byName["cloud-ws"]?.isPausedCloudPeer == true)
        #expect(byName["offline-mac"]?.isPausedCloudPeer == false)
        #expect(byName["plain-paused"]?.isPausedCloudPeer == false)
        #expect(byName["connected-box"]?.isPausedCloudPeer == false)
    }
}
