import CmuxNextDevices
@testable import CmuxNextMacScreen
import CmuxNextTestSupport
import CryptoKit
import Foundation
import Testing

/// Software keys: tests only (the app's keys are in the Secure Enclave).
nonisolated private struct ApprovedPhoneTestDeviceKeys: DeviceKeyMaterial {
    let signing = P256.Signing.PrivateKey()
    let agreement = P256.KeyAgreement.PrivateKey()
    var signingPublicKey: P256.Signing.PublicKey { signing.publicKey }
    var agreementPublicKey: P256.KeyAgreement.PublicKey { agreement.publicKey }
    func signature(for message: Data) throws -> P256.Signing.ECDSASignature { try signing.signature(for: message) }
    func open(_ ciphertext: Data, encapsulatedKey: Data, info: Data) throws -> Data {
        var recipient = try HPKE.Recipient(privateKey: agreement, ciphersuite: RelaySealing.ciphersuite, info: info,
                                           encapsulatedKey: encapsulatedKey)
        return try recipient.open(ciphertext)
    }
}

@MainActor
private func approvedPhoneTestHub() -> DeviceHub {
    let identity = DeviceIdentity(deviceID: UUID(), keys: ApprovedPhoneTestDeviceKeys())
    let client = DeviceHubClient(baseURL: URL(string: "https://hub.invalid")!, identity: identity,
                                 tokens: DeviceHubAccountToken { throw DeviceHubError.notSignedIn })
    return DeviceHub(client: client, secrets: MemoryRelaySecretStore(), deviceName: "Test Mac")
}

/// Screen Sharing from an approved phone (cmux-next-ios SECURITY.md, T45): a phone this Mac paired with Full access on
/// sees and controls the Mac with no prompt, once at the scope it asked, storing nothing; every other requester, and any
/// doubt about which phone asks, still gets the prompt.
@MainActor @Suite(.closesItsWindows)
struct MacScreenApprovedPhoneTests {
    /// The prompt following `hub`, with the viewer listed on it as `platform`, the paired `phones`, and the hub's
    /// answers recorded instead of sent.
    private static func prompt(hub: DeviceHub, platform: DevicePlatform?, stored: DeviceScope? = nil, namesakes: Int = 1,
                               phones: [MacScreenApprovedPhone]) -> (MacScreenApprovalPrompt, Answers) {
        let prompt = MacScreenApprovalPrompt()
        let answers = Answers()
        prompt.hub = { hub }
        prompt.pairedPhones = { phones }
        prompt.viewerOnHub = { _, _ in (platform, stored, namesakes) }
        prompt.allowAtOnce = { _, request, answer in
            answers.items.append("\(request.id) \(answer.decision.rawValue) \(answer.scope.rawValue)")
            return true
        }
        return (prompt, answers)
    }

    @MainActor final class Answers { var items: [String] = [] }

    /// Lets the prompt's check run until `done` holds (it awaits nothing but the test's own closures).
    private static func settle(_ done: () -> Bool) async {
        for _ in 0..<1_000 where !done() { await Task.yield() }
    }

    @Test func anApprovedFullAccessPhoneIsAllowedWithNoPrompt() async {
        let hub = approvedPhoneTestHub()
        let (prompt, answers) = Self.prompt(hub: hub, platform: .ios, stored: .view,
                                            phones: [MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true)])
        defer { prompt.update([]) }
        prompt.update([SessionRequest(id: "full", viewerId: "phone", viewerName: "Aziz's iPhone", scope: .full)])
        #expect(prompt.panelFrame == nil)
        await Self.settle { answers.items.count == 1 }
        prompt.update([SessionRequest(id: "view", viewerId: "phone", viewerName: "Aziz's iPhone", scope: .view)])
        await Self.settle { answers.items.count == 2 }
        // Once at the scope asked, whatever was stored: nothing is remembered, so each request is decided again.
        #expect(answers.items == ["full once full", "view once view"])
        #expect(prompt.current == nil)
        #expect(prompt.panelFrame == nil)
    }

    /// Why it asks, the viewer's platform on the hub, the paired phone, the access stored for the viewer, and how many
    /// of the account's hub devices carry its name.
    nonisolated static let others: [(String, DevicePlatform, MacScreenApprovedPhone, DeviceScope?, Int)] = [
        ("full access off", .ios, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: false), nil, 1),
        ("full access unread", .ios, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: nil), nil, 1),
        ("another phone", .ios, MacScreenApprovedPhone(name: "Other iPhone", fullAccess: true), nil, 1),
        ("a machine", .macos, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true), nil, 1),
        ("person chose Ask", .ios, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true), DeviceScope.ask, 1),
        ("a hub namesake", .ios, MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true), nil, 2),
    ]

    @Test(arguments: others)
    func everyOtherRequesterStillGetsThePrompt(_ why: String, platform: DevicePlatform, phone: MacScreenApprovedPhone,
                                                stored: DeviceScope?, namesakes: Int) async throws {
        let hub = approvedPhoneTestHub()
        let (prompt, answers) = Self.prompt(hub: hub, platform: platform, stored: stored, namesakes: namesakes,
                                            phones: [phone])
        defer { prompt.update([]) }
        let request = SessionRequest(id: "s1", viewerId: "viewer", viewerName: "Aziz's iPhone", scope: .full)
        prompt.update([request])
        await Self.settle { prompt.current != nil }
        #expect(prompt.current == request, "\(why)")
        _ = try #require(prompt.panelFrame)
        #expect(answers.items.isEmpty)
    }

    /// Two paired phones with one name: which one asks is not certain, so the person is asked.
    @Test func twoPairedPhonesWithOneNameStillGetThePrompt() async throws {
        let hub = approvedPhoneTestHub()
        let twin = MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true)
        let (prompt, answers) = Self.prompt(hub: hub, platform: .ios, phones: [twin, twin])
        defer { prompt.update([]) }
        prompt.update([SessionRequest(id: "s1", viewerId: "viewer", viewerName: "Aziz's iPhone", scope: .full)])
        await Self.settle { prompt.current != nil }
        _ = try #require(prompt.panelFrame)
        #expect(answers.items.isEmpty)
    }

    /// The hub has not loaded this Mac's permissions: the stored access is unknown, so it reads as Ask. Loaded with no
    /// row for the viewer: none stored. Every hub device with the viewer's name counts.
    @Test func theViewerReadsUnloadedPermissionsAsAsk() {
        let request = SessionRequest(id: "s1", viewerId: "phone", viewerName: "Aziz's iPhone", scope: .full)
        let devices = [HubDevice(id: "phone", name: "Aziz's iPhone", platform: .ios)]
        let unloaded = MacScreenApprovedPhone.viewer(request, devices: devices, permissions: nil)
        #expect(unloaded.platform == .ios)
        #expect(unloaded.stored == .ask)
        #expect(unloaded.namesakes == 1)
        #expect(MacScreenApprovedPhone.viewer(request, devices: devices, permissions: []).stored == nil)
        let view = [HubPermission(viewerId: "phone", scope: .view)]
        #expect(MacScreenApprovedPhone.viewer(request, devices: devices, permissions: view).stored == .view)
        let twins = devices + [HubDevice(id: "other", name: "Aziz's iPhone", platform: .ios)]
        #expect(MacScreenApprovedPhone.viewer(request, devices: twins, permissions: []).namesakes == 2)
        // The same request answered with nothing loaded asks.
        let phones = [MacScreenApprovedPhone(name: "Aziz's iPhone", fullAccess: true)]
        #expect(MacScreenApprovedPhone.answer(request, viewerPlatform: .ios, stored: unloaded.stored,
                                              hubNamesakes: 1, phones: phones) == nil)
    }

    @Test func withNoPairedPhonesSetEveryRequestShowsAtOnce() throws {
        let prompt = MacScreenApprovalPrompt()
        defer { prompt.update([]) }
        prompt.hub = { approvedPhoneTestHub() }
        prompt.update([SessionRequest(id: "s1", viewerId: "v1", viewerName: "Laptop", scope: .view)])
        _ = try #require(prompt.panelFrame)
    }
}
