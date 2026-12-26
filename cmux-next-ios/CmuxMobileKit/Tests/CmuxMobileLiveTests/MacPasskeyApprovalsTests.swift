#if DEBUG
import CmuxMobileTransport
import CryptoKit
import Foundation
import LocalAuthentication
import Testing
@testable import CmuxMobileLive

/// The phone's side of `passkey-approval`, over the channel a Mac's host speaks: what the person
/// sees, what goes back to the Mac, and what never does.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct MacPasskeyApprovalsTests {
    /// A Mac's host on the `passkey-approval` service, driven by the test.
    final class HostLink: MacLink, LinkChannel, @unchecked Sendable {
        let transport: CmuxMobileTransport.TransportKind = .webRTC
        let connectedPath: LinkPathKind? = .direct
        let states = AsyncStream<LinkState> { _ in }
        let id: UInt32 = 1
        private let toPhone = AsyncStream.makeStream(of: Data.self)
        private let fromPhone = AsyncStream.makeStream(of: Data.self)

        func openChannel(service: String, args: [String: String]) async throws -> any LinkChannel {
            guard service == "passkey-approval" else { throw LinkError(code: "unknown_service", message: service) }
            return self
        }
        func ping() async throws -> UInt32 { 1 }
        func close() async { toPhone.continuation.finish() }

        func send(_ data: Data) async throws { fromPhone.continuation.yield(data) }
        func receive() async throws -> Data? {
            for await message in toPhone.stream { return message }
            return nil
        }
        func close(code: String, reason: String) async { await close() }

        func say(_ message: [String: Any]) {
            // In frames, as the link splits a long message.
            var rest = try! JSONSerialization.data(withJSONObject: message) + Data([0x0A])
            while !rest.isEmpty {
                toPhone.continuation.yield(Data(rest.prefix(200)))
                rest = Data(rest.dropFirst(200))
            }
        }
        /// The phone's next message.
        func heard() async -> [String: Any] {
            for await data in fromPhone.stream {
                return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            }
            return [:]
        }
    }

    /// Face ID that waits for the test.
    @MainActor final class FaceID {
        private(set) var asked = 0
        private var waiting: CheckedContinuation<Void, Never>?
        func check() async { asked += 1; await withCheckedContinuation { waiting = $0 } }
        func pass() { waiting?.resume(); waiting = nil }
        /// Waits until it is on screen.
        func shows() async { while waiting == nil { await Task.yield() } }
    }

    static let challenge = Data((0..<32).map { UInt8($0) })

    static func request(_ id: String, _ kind: String, origin: String = "https://login.example.com", rpID: String = "example.com",
                        verification: String = "preferred", allow: [String] = [], millis: Int = 60_000) -> [String: Any] {
        var options: [String: Any] = ["challenge": challenge.base64URL]
        if kind == "get" {
            options["rpId"] = rpID
            options["userVerification"] = verification
            options["allowCredentials"] = allow.map { ["type": "public-key", "id": $0] }
        } else {
            options["rp"] = ["id": rpID, "name": "Example"]
            options["user"] = ["id": Data("user-1".utf8).base64URL, "name": "ana@example.com\u{202E}\n", "displayName": "Ana"]
            options["pubKeyCredParams"] = [["type": "public-key", "alg": -7]]
            options["authenticatorSelection"] = ["userVerification": verification]
        }
        return ["t": "request", "id": id, "kind": kind, "origin": origin, "rp_id": rpID, "options": options, "expires_in_ms": millis]
    }

    static func approvals(store: MemorySecretStore = MemorySecretStore(),
                          check: @escaping TestPasskeyAuthenticator.Check = { _, _ in nil }) -> MacPasskeyApprovals {
        MacPasskeyApprovals(authenticator: TestPasskeyAuthenticator(store: store, enclave: false, check: check))
    }

    static func bytes(_ response: [String: Any]?, _ field: String) throws -> Data {
        try #require(Data(base64URL: response?[field] as? String))
    }

    /// Waits for the sheet to show (or drop) a request.
    func shown(_ approvals: MacPasskeyApprovals, _ id: String?) async {
        while approvals.current?.request.id != id { await Task.yield() }
    }

    /// Makes a passkey through the sheet; the answer's public key is what the site would keep.
    func create(_ approvals: MacPasskeyApprovals, on link: HostLink) async throws -> (id: String, key: P256.Signing.PublicKey) {
        link.say(Self.request("make", "create"))
        await shown(approvals, "make")
        #expect(approvals.account == "ana@example.com", "a page's name shows no hidden characters")
        await approvals.approve(try #require(approvals.current?.id))
        let answer = await link.heard()
        #expect(answer["t"] as? String == "answer" && answer["id"] as? String == "make")
        let credential = try #require(answer["response"] as? [String: Any])
        let response = credential["response"] as? [String: Any]
        let data = try Self.bytes(response, "authenticatorData")
        #expect(data.count == 164 && data[32] == 0x41, "present, attested, not verified: no Face ID here")
        #expect(try Self.bytes(response, "attestationObject").suffix(164) == data)
        let key = try P256.Signing.PublicKey(derRepresentation: Self.bytes(response, "publicKey"))
        #expect(data.suffix(77).dropFirst(10).prefix(32) == key.rawRepresentation.prefix(32))
        return (try #require(credential["id"] as? String), key)
    }

    @Test func aPasskeyMadeOnThePhoneSignsInOnTheMac() async throws {
        let approvals = Self.approvals(), link = HostLink()
        let reading = Task { await approvals.read(on: link, macName: "Studio") }
        let made = try await create(approvals, on: link)

        link.say(Self.request("in", "get", allow: [made.id]))
        await shown(approvals, "in")
        #expect(approvals.current?.macName == "Studio" && approvals.current?.request.host == "login.example.com")
        await approvals.approve(try #require(approvals.current?.id))
        #expect(approvals.current == nil)
        let answer = await link.heard()
        let response = (answer["response"] as? [String: Any])?["response"] as? [String: Any]
        let client = try Self.bytes(response, "clientDataJSON"), data = try Self.bytes(response, "authenticatorData")
        let read = try JSONSerialization.jsonObject(with: client) as? [String: Any]
        #expect(read?["type"] as? String == "webauthn.get")
        #expect(read?["challenge"] as? String == Self.challenge.base64URL)
        #expect(read?["origin"] as? String == "https://login.example.com")
        #expect(data.prefix(32) == Data(SHA256.hash(data: Data("example.com".utf8))))
        let signature = try P256.Signing.ECDSASignature(derRepresentation: Self.bytes(response, "signature"))
        #expect(made.key.isValidSignature(signature, for: data + Data(SHA256.hash(data: client))))
        await link.close()
        await reading.value
    }

    /// An address its RP ID does not cover never reaches the person.
    @Test(arguments: [
        ("https://example.com.evil.test", "example.com"), ("http://example.com", "example.com"),
        ("https://notexample.com", "example.com"), ("https://example.com/path", "example.com"),
        ("https://a@example.com", "example.com"), ("https://example.com", "login.example.com"), ("https://example.com", "com"),
    ])
    func aRequestThatDoesNotFitItsSiteIsNeverShown(origin: String, rpID: String) async {
        let approvals = Self.approvals(), link = HostLink()
        let reading = Task { await approvals.read(on: link, macName: "Studio") }
        link.say(Self.request("bad", "get", origin: origin, rpID: rpID))
        let answer = await link.heard()
        #expect(answer["t"] as? String == "decline" && answer["unavailable"] as? Bool == true)
        #expect(approvals.current == nil)
        reading.cancel()
        await link.close()
    }

    /// Taken back while Face ID is up (the tab went elsewhere, or the link dropped): the sheet
    /// closes at once and the answer Face ID then allows goes nowhere.
    @Test(arguments: [true, false]) func aRequestTakenBackDuringFaceIDSendsNothing(linkDrops: Bool) async throws {
        let store = MemorySecretStore(), seed = HostLink(), making = Self.approvals(store: store)
        let seeding = Task { await making.read(on: seed, macName: "Studio") }
        _ = try await create(making, on: seed)
        await seed.close()
        await seeding.value

        let face = FaceID(), link = HostLink()
        let approvals = Self.approvals(store: store) { _, _ in await face.check(); return true }
        let reading = Task { await approvals.read(on: link, macName: "Studio") }
        link.say(Self.request("in", "get"))
        await shown(approvals, "in")
        let asked = try #require(approvals.current?.id)
        let approving = Task { await approvals.approve(asked) }
        await face.shows()
        #expect(approvals.answering)
        if linkDrops { await link.close() } else { link.say(["t": "cancel", "id": "in", "reason": "cancelled"]) }
        await shown(approvals, nil)
        #expect(!approvals.answering)
        face.pass()
        await approving.value
        // The next thing the Mac hears is about the next request, or nothing at all.
        if !linkDrops {
            link.say(Self.request("next", "get", origin: "https://other.test", rpID: "other.test"))
            await shown(approvals, "next")
            await approvals.decline(try #require(approvals.current?.id))
            #expect(await link.heard()["id"] as? String == "next")
            await link.close()
        }
        await reading.value
    }

    /// A new passkey whose request was taken back during Face ID never replaces the one the site knows.
    @Test func aPasskeyTheSiteNeverHeardOfReplacesNothing() async throws {
        let store = MemorySecretStore(), link = HostLink(), face = FaceID(), slow = HostLink()
        let quick = Self.approvals(store: store)
        let approvals = Self.approvals(store: store) { _, _ in await face.check(); return true }
        let reading = Task { await quick.read(on: link, macName: "Studio") }
        let readingSlow = Task { await approvals.read(on: slow, macName: "Studio") }
        let made = try await create(quick, on: link)

        slow.say(Self.request("again", "create"))
        await shown(approvals, "again")
        let asked = try #require(approvals.current?.id)
        let approving = Task { await approvals.approve(asked) }
        await face.shows()
        slow.say(["t": "cancel", "id": "again", "reason": "cancelled"])
        await shown(approvals, nil)
        face.pass()
        await approving.value

        link.say(Self.request("in", "get"))
        await shown(quick, "in")
        await quick.approve(try #require(quick.current?.id))
        let answer = await link.heard()
        #expect((answer["response"] as? [String: Any])?["id"] as? String == made.id)
        await link.close()
        await slow.close()
        await reading.value
        await readingSlow.value
    }

    /// An answer the Mac never took (its cancel crossed it, or the link was dead): the site may not know the new
    /// passkey, so the one before still signs in. Once the Mac took it, the new one does.
    @Test(arguments: [true, false]) func aNewPasskeyIsTheAccountsOnlyOnceTheMacTookIt(taken: Bool) async throws {
        let approvals = Self.approvals(), link = HostLink()
        let reading = Task { await approvals.read(on: link, macName: "Studio") }
        let old = try await create(approvals, on: link)
        link.say(["t": "accepted", "id": "make"])
        let new = try await create(approvals, on: link)
        link.say(["t": taken ? "accepted" : "cancel", "id": "make", "reason": "expired"])

        link.say(Self.request("in", "get"))
        await shown(approvals, "in")
        await approvals.approve(try #require(approvals.current?.id))
        #expect((await link.heard()["response"] as? [String: Any])?["id"] as? String == (taken ? new.id : old.id))
        // The other is still there for a site that names it.
        link.say(Self.request("named", "get", allow: [taken ? old.id : new.id]))
        await shown(approvals, "named")
        await approvals.approve(try #require(approvals.current?.id))
        #expect((await link.heard()["response"] as? [String: Any])?["id"] as? String == (taken ? old.id : new.id))
        await link.close()
        await reading.value
    }

    /// A page that requires the person verified gets no answer from a device that cannot do it.
    @Test func requiredVerificationIsNeverFaked() async throws {
        let approvals = Self.approvals(), link = HostLink()
        let reading = Task { await approvals.read(on: link, macName: "Studio") }
        _ = try await create(approvals, on: link)
        link.say(Self.request("in", "get", verification: "required"))
        await shown(approvals, "in")
        await approvals.approve(try #require(approvals.current?.id))
        let answer = await link.heard()
        #expect(answer["t"] as? String == "decline" && answer["unavailable"] as? Bool == true)
        await link.close()
        await reading.value
    }

    /// Its time over with no word from the Mac: the sheet goes.
    @Test func aRequestLeavesWhenItsTimeIsOver() async {
        let approvals = Self.approvals(), link = HostLink()
        let reading = Task { await approvals.read(on: link, macName: "Studio") }
        link.say(Self.request("in", "get", millis: 300))
        await shown(approvals, "in")
        await shown(approvals, nil)
        await link.close()
        await reading.value
    }
}
#endif
