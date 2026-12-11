import Foundation
import Testing
@testable import CmuxNextMobile

/// hostd tells a waiting phone "asked" only for the requests this app puts before its person
/// (`pair_asking`); a phone the app lets in by itself is only held, so a paired phone that
/// reconnects never says "Approve this iPhone" for the seconds the app takes (cmux-next-ios
/// `pairing.rs`).
@Suite struct MobileHostPairAskingTests {
    static let identity = "04" + String(repeating: "aa", count: 64)
    static let approval = "04" + String(repeating: "bb", count: 64)

    static func object(_ line: Data) throws -> [String: Any] {
        #expect(line.last == 0x0A)
        return try #require(try JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
    }

    /// The whole waiting set, one row per request with its exact keys; a machine has no approval key.
    @Test func theLineNamesEachWaitingRequestsKeys() throws {
        let phone = MobileHostPairRequest(phoneDeviceID: "p1", name: "iPhone", identityKey: Self.identity, approvalKey: Self.approval)
        let mac = MobileHostPairRequest(phoneDeviceID: "m1", name: "Mac", identityKey: Self.identity, approvalKey: "", kind: "mac")
        let iroh = MobileHostPairRequest(phoneDeviceID: "i1", name: "Old", identityKey: Self.identity, approvalKey: Self.approval,
                                         transport: .iroh)
        let object = try Self.object(MobileHostLaunch.pairAskingLine([phone, mac, iroh]))
        #expect(object["type"] as? String == "pair_asking")
        #expect(object["requests"] as? [[String: String]] == [
            ["id": "p1", "identity_key": Self.identity, "approval_key": Self.approval, "kind": "phone"],
            ["id": "m1", "identity_key": Self.identity, "approval_key": "", "kind": "mac"],
        ], "hostd's own requests only")
    }

    /// Nobody waiting: an empty set, so a phone told it is asked is asked no longer.
    @Test func anEmptySetIsSaid() throws {
        let object = try Self.object(MobileHostLaunch.pairAskingLine([]))
        #expect(object["requests"] as? [[String: String]] == [])
    }

    /// The newest set is kept for the next hostd start, as the devices line is.
    @Test func theNewestSetGoesToTheNextHostd() throws {
        let supervisor = MobileHostSupervisor()
        #expect(supervisor.askingForNextHostd() == nil)
        let phone = MobileHostPairRequest(phoneDeviceID: "p1", name: "iPhone", identityKey: Self.identity, approvalKey: Self.approval)
        supervisor.setPairAsking([phone])
        supervisor.setPairAsking([])
        let object = try Self.object(try #require(supervisor.askingForNextHostd()))
        #expect(object["requests"] as? [[String: String]] == [])
    }
}
