import CmuxNextCompat
import CmuxNextMobile
@testable import CmuxNextMobileHost
import Foundation
import Testing

/// The iPhone host tells hostd which requests it puts before its person (`pair_asking`) on every
/// change of its waiting set: a request it starts waiting on is asked; one answered, revoked or
/// reset is asked no longer. A request it lets in by itself never enters the set, so that phone is
/// only held and never says "Approve this iPhone".
@MainActor @Suite struct IPhoneHostPairAskingTests {
    static let identity = "04" + String(repeating: "aa", count: 64)
    static let approval = "04" + String(repeating: "bb", count: 64)
    static let request = MobileHostPairRequest(phoneDeviceID: "p1", name: "iPhone", identityKey: identity, approvalKey: approval)

    /// The phone device ids the next hostd would hear as asked.
    static func asked(_ host: IPhoneHostService) throws -> [String] {
        guard let line = host.supervisor.askingForNextHostd() else { return [] }
        let object = try #require(try JSONSerialization.jsonObject(with: line.dropLast()) as? [String: Any])
        return (object["requests"] as? [[String: String]] ?? []).compactMap { $0["id"] }
    }

    @Test func aWaitingRequestIsAskedUntilItIsAnswered() throws {
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()))
        #expect(try Self.asked(host) == [], "nothing waits at first")
        #expect(host.prompts.receive(Self.request, at: Date()) == .ask)
        #expect(try Self.asked(host) == ["p1"], "a request the person is asked about")
        // A retry of the same request changes nothing; the person's answer ends it.
        _ = host.prompts.receive(Self.request, at: Date())
        #expect(try Self.asked(host) == ["p1"])
        #expect(host.answerPairRequest(id: "p1", allow: false))
        #expect(try Self.asked(host) == [], "answered: asked no longer")
    }

    @Test func aRevokedOrResetRequestIsAskedNoLonger() throws {
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()))
        _ = host.prompts.receive(Self.request, at: Date())
        host.revokePhone(id: "p1")
        #expect(try Self.asked(host) == [], "a removed phone's request goes")
        _ = host.prompts.receive(Self.request, at: Date())
        host.resetPrompts()
        #expect(try Self.asked(host) == [], "the account changed")
    }

    /// Another build's dev phone waits quietly (a Settings row): it is asked too, since the person can
    /// answer it there.
    @Test func aQuietRequestIsAskedToo() throws {
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()))
        #expect(host.prompts.receive(Self.request, at: Date(), quietly: true) == .waitsQuietly)
        #expect(try Self.asked(host) == ["p1"])
    }
}
