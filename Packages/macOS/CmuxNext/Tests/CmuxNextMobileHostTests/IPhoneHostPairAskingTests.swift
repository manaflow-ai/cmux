import CmuxNextCompat
import CmuxNextWakeupsTestSupport
import CmuxNextMobile
@testable import CmuxNextMobileHost
import Foundation
import Testing

/// The iPhone host tells hostd which requests it puts before its person (`pair_asking`) on every
/// change of its waiting set: a request it starts waiting on is asked; one answered, revoked or
/// reset is asked no longer. A request it lets in by itself never enters the set, so that phone is
/// only held and never says "Approve this iPhone".
///
/// The tests wait with `IPhoneHostDaemonRetryTests.until`, which yields until its condition holds: the
/// time limit turns a list that never loads into a failure instead of a hung CI job, as in the suite
/// those helpers come from.
@MainActor @Suite(.timeLimit(.minutes(1))) struct IPhoneHostPairAskingTests {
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

    /// A host signed in to "user" with connections on and the paired list still loading, its
    /// dev auto-approve and Approve Phone Requests Automatically as given; hostd never starts.
    static func signedIn(devAutoApprove: IPhoneDevAutoApprove? = nil, autoApprovePhones: Bool = false,
                         directory: URL) async throws -> IPhoneHostService {
        let host = IPhoneHostDaemonRetryTests.host(socket: IPhoneHostDaemonRetryTests.Socket(failures: .max),
                                                   reads: IPhoneHostDaemonRetryTests.Reads(), clock: ManualClock(),
                                                   directory: directory)
        host.dependencies?.devAutoApprove = devAutoApprove
        host.dependencies?.autoApprovePhones = { autoApprovePhones }
        let toggle = IPhoneHostDaemonRetryTests.Toggle()
        host.follow(allowed: { toggle.on })
        // Connections on first; then the sign-in, whose list read finishes later.
        try await IPhoneHostDaemonRetryTests.until { host.allowed }
        host.accountChanged(IPhoneHostDaemonRetryTests.account)
        return host
    }

    /// A phone the app lets in by itself is never put before the person, so hostd only holds it:
    /// a request that comes while the list loads (a relaunch), then the dev auto-approve of this
    /// tag's phone, then Approve Phone Requests Automatically. Each ends paired, never asked.
    @Test(arguments: [("dev auto-approve", "dev.cmux.mobile.pair-fast-v1"), ("the setting", "com.cmux.app")])
    func aPhoneTheAppLetsInByItselfIsNeverAsked(path: String, bundleID: String) async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let dev = path == "dev auto-approve"
        let host = try await Self.signedIn(devAutoApprove: dev ? IPhoneDevAutoApproveTests.auto() : nil, autoApprovePhones: !dev,
                                 directory: directory)
        defer { host.stop() }
        let request = MobileHostPairRequest(phoneDeviceID: "p1", name: "iPhone", identityKey: Self.identity,
                                            approvalKey: Self.approval, bundleID: bundleID)
        // The list is not in yet: the request is held for it, and nobody is asked.
        #expect(host.pairedStore.current == nil)
        host.pairingEvent(.pairRequest(request))
        #expect(try Self.asked(host) == [], "\(path): held while the list loads")
        // The list comes in and the held request is decided by the app itself.
        try await IPhoneHostDaemonRetryTests.until { host.pairedStore.trusts(request) }
        #expect(try Self.asked(host) == [], "\(path): let in, never asked")
        #expect(host.prompts.pending.isEmpty)
    }

    /// The same host with neither switch on asks the person: the request enters the set.
    @Test func aPhoneTheAppCannotLetInIsAsked() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = try await Self.signedIn(directory: directory)
        defer { host.stop() }
        let request = MobileHostPairRequest(phoneDeviceID: "p1", name: "iPhone", identityKey: Self.identity,
                                            approvalKey: Self.approval, bundleID: "com.cmux.app")
        host.pairingEvent(.pairRequest(request))
        try await IPhoneHostDaemonRetryTests.until { host.pairedStore.current != nil }
        try await IPhoneHostDaemonRetryTests.until { !host.prompts.pending.isEmpty }
        #expect(try Self.asked(host) == ["p1"])
        #expect(!host.pairedStore.trusts(request))
    }

    /// Another build's dev phone waits quietly (a Settings row): it is asked too, since the person can
    /// answer it there.
    @Test func aQuietRequestIsAskedToo() throws {
        let host = IPhoneHostService(loginKeychain: LoginKeychain(), pairedStore: MobileHostPairedStore(seal: MobileHostMemoryPairingSeal()))
        #expect(host.prompts.receive(Self.request, at: Date(), quietly: true) == .waitsQuietly)
        #expect(try Self.asked(host) == ["p1"])
    }
}
