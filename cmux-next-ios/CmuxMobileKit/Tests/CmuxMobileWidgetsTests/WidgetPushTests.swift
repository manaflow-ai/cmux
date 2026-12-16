import CmuxMobileNotifications
import CryptoKit
import Foundation
import Testing
@testable import CmuxMobileWidgets

/// Widget push (PROTOCOL.md "Widget push"): the slice the Mac seals, how the extension opens
/// and merges it, and the read key's header.
struct WidgetPushTests {
    static let golden = """
    {"v":1,"mac":"mac-a","macName":"Studio","seq":1765800000000,"takenAt":"2026-12-15T12:00:00Z",
     "workspaces":[{"id":"w1","name":"cmux","mac":"Studio","branch":"main","unread":2,"agents":1,"updatedAt":"2026-12-15T11:59:00Z"}],
     "agents":[{"id":"a1","name":"Proration fix","kind":"claude","state":"waiting","workspace":"cmux","mac":"Studio",
                "lastMessage":"May I run the migration?","updatedAt":"2026-12-15T11:58:00Z","url":"cmux://tab/tab_1"}],
     "notifications":[{"id":"n1","title":"Claude","body":"Needs permission","kind":"permission","at":"2026-12-15T11:58:30Z"}]}
    """

    static func date(_ text: String) -> Date { ISO8601DateFormatter().date(from: text)! }

    /// A phone paired with one Mac: its push key, the trust record and the Mac's identity key.
    struct Pairing {
        let keys = PushKeys(store: PushMemoryStore(), enclave: false)
        let mac = P256.Signing.PrivateKey()
        let phone = "phone-1"
        let user = "user-1"

        var trust: PushTrust {
            PushTrust(user: user, phone: phone, macs: ["mac-a": .init(identityKey: PushSignature.hex(mac.publicKey.x963Representation))])
        }

        /// What the Worker returns for a slice the Mac sealed and signed; `sealSeq` and
        /// `recipient` let a test break one part.
        func sealed(_ plaintext: Data, mac macID: String = "mac-a", seq: UInt64, sealSeq: UInt64? = nil,
                    recipient: Data? = nil, signer: P256.Signing.PrivateKey? = nil) throws -> SealedWidgetSlice {
            let to = try recipient ?? keys.publicKey(user: user)
            let box = try PushSeal.seal(plaintext, to: to, context: PushSeal.widgetContext(mac: macID, phone: phone, seq: sealSeq ?? seq))
            let signature = try (signer ?? mac).signature(for: SealedWidgetSlice.signedMessage(mac: macID, phone: phone, seq: seq, box: box))
            return SealedWidgetSlice(mac: macID, seq: seq, box: box, sig: PushSignature.hex(signature.rawRepresentation),
                                     storedAt: "2026-12-15T12:00:01Z")
        }

        func body(_ slices: [SealedWidgetSlice]) throws -> Data {
            try JSONEncoder().encode(["slices": slices])
        }
    }

    static func slice(seq: UInt64, takenAt: Date = date("2026-12-15T12:00:00Z"), agent: String = "new") -> WidgetPushSlice {
        WidgetPushSlice(mac: "mac-a", macName: "Studio", seq: seq, takenAt: takenAt,
                        workspaces: [.init(id: "w-new", name: "new", mac: "Studio")],
                        agents: [.init(id: agent, name: agent, kind: "claude", state: "running", mac: "Studio")],
                        notifications: [.init(id: "n-new", title: "t", body: "b", kind: "info", at: takenAt)])
    }

    static func encoded(_ slice: WidgetPushSlice) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(slice)
    }

    static let stored = CmuxWidgetSnapshot(
        takenAt: date("2026-12-15T10:00:00Z"), connected: false, macs: ["Studio", "Laptop"],
        workspaces: [.init(id: "w-old", name: "old", mac: "Studio"), .init(id: "w-laptop", name: "laptop", mac: "Laptop")],
        agents: [.init(id: "a-old", name: "old", kind: "codex", state: "idle", mac: "Studio"),
                 .init(id: "a-laptop", name: "laptop", kind: "codex", state: "idle", mac: "Laptop")],
        notifications: [.init(id: "n-old", title: "old", body: "", kind: "info", at: date("2026-12-15T09:00:00Z"), mac: "Studio"),
                        .init(id: "n-app", title: "app", body: "", kind: "info", at: date("2026-12-15T09:30:00Z"))],
        answers: ["What is up?": .init(text: "All green", at: date("2026-12-15T09:00:00Z"))]
    )

    // MARK: Slice

    @Test func aSliceDecodesFromTheMacsJSON() throws {
        let slice = try #require(WidgetPushSlice.decode(Data(Self.golden.utf8)))
        #expect(slice.mac == "mac-a")
        #expect(slice.macName == "Studio")
        #expect(slice.seq == 1_765_800_000_000)
        #expect(slice.takenAt == Self.date("2026-12-15T12:00:00Z"))
        #expect(slice.workspaces.first?.unread == 2)
        #expect(slice.workspaces.first?.updatedAt == Self.date("2026-12-15T11:59:00Z"))
        #expect(slice.agents.first?.state == "waiting")
        #expect(slice.agents.first?.url == "cmux://tab/tab_1")
        #expect(slice.notifications.first?.at == Self.date("2026-12-15T11:58:30Z"))
        #expect(slice.notifications.first?.mac == nil)
    }

    @Test func anotherVersionOrAnUnnamedMacIsNoSlice() {
        #expect(WidgetPushSlice.decode(Data(Self.golden.replacingOccurrences(of: "\"v\":1", with: "\"v\":2").utf8)) == nil)
        #expect(WidgetPushSlice.decode(Data(Self.golden.replacingOccurrences(of: "\"macName\":\"Studio\"", with: "\"macName\":\"\"").utf8)) == nil)
        #expect(WidgetPushSlice.decode(Data("{}".utf8)) == nil)
    }

    // MARK: Merge

    @Test func aNewerSliceReplacesThatMacsItemsOnly() throws {
        let merged = try #require(WidgetPushMerge.merge([Self.slice(seq: 5)], into: Self.stored, state: WidgetPushState()))
        let snapshot = merged.snapshot
        #expect(snapshot.workspaces.map(\.id).sorted() == ["w-laptop", "w-new"])
        #expect(snapshot.agents.map(\.id).sorted() == ["a-laptop", "new"])
        #expect(snapshot.notifications.map(\.id) == ["n-new", "n-app"])
        #expect(snapshot.notifications.first?.mac == "Studio")
        #expect(snapshot.answers == Self.stored.answers)
        #expect(snapshot.macs == ["Studio", "Laptop"])
        #expect(snapshot.connected)
        #expect(merged.state.seqs == ["mac-a": 5])
    }

    @Test func anOlderOrRepeatedSliceIsIgnored() {
        let state = WidgetPushState(seqs: ["mac-a": 5])
        #expect(WidgetPushMerge.merge([Self.slice(seq: 5)], into: Self.stored, state: state) == nil)
        #expect(WidgetPushMerge.merge([Self.slice(seq: 4)], into: Self.stored, state: state) == nil)
    }

    @Test func theNewestOfSeveralSlicesWins() throws {
        let merged = try #require(WidgetPushMerge.merge([Self.slice(seq: 9, agent: "nine"), Self.slice(seq: 7, agent: "seven")],
                                                        into: Self.stored, state: WidgetPushState()))
        #expect(merged.snapshot.agents.map(\.id).sorted() == ["a-laptop", "nine"])
        #expect(merged.state.seqs["mac-a"] == 9)
    }

    @Test func aSliceTakenBeforeTheAppsOwnDataIsIgnored() {
        let state = WidgetPushState(liveAt: Self.date("2026-12-15T12:30:00Z"))
        #expect(WidgetPushMerge.merge([Self.slice(seq: 5)], into: Self.stored, state: state) == nil)
    }

    @Test func theAppsWriteMarksItsDataLive() {
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        store.write(snapshot: Self.stored)
        #expect(store.pushState().liveAt == Self.stored.takenAt)
    }

    // MARK: Opening

    @Test func aSealedSliceOpensAndMerges() throws {
        let pairing = Pairing()
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        store.write(merged: Self.stored, push: WidgetPushState())
        let body = try pairing.body([pairing.sealed(Data(Self.golden.utf8), seq: 1_765_800_000_000)])
        #expect(WidgetPushSync.apply(response: body, trust: pairing.trust, keys: pairing.keys, store: store))
        #expect(store.snapshot().agents.map(\.id).sorted() == ["a-laptop", "a1"])
        #expect(store.pushState().seqs["mac-a"] == 1_765_800_000_000)
        #expect(store.snapshot().answers == Self.stored.answers)
    }

    @Test func aBadSignatureIsIgnored() throws {
        let pairing = Pairing()
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        store.write(merged: Self.stored, push: WidgetPushState())
        let forged = try pairing.sealed(Data(Self.golden.utf8), seq: 1_765_800_000_000, signer: P256.Signing.PrivateKey())
        #expect(!WidgetPushSync.apply(response: try pairing.body([forged]), trust: pairing.trust, keys: pairing.keys, store: store))
        #expect(store.snapshot() == Self.stored)
    }

    @Test func aBoxThatWillNotOpenIsIgnored() throws {
        let pairing = Pairing()
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        store.write(merged: Self.stored, push: WidgetPushState())
        let plaintext = Data(Self.golden.utf8)
        let otherKey = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        let toAnotherPhone = try pairing.sealed(plaintext, seq: 1_765_800_000_000, recipient: otherKey)
        let otherSeq = try pairing.sealed(plaintext, seq: 1_765_800_000_000, sealSeq: 1)
        var garbled = try pairing.sealed(plaintext, seq: 1_765_800_000_000)
        garbled.box = "not-a-box"
        for slice in [toAnotherPhone, otherSeq] {
            #expect(throws: SealedPush.Failure.unopened) { try slice.open(trust: pairing.trust, keys: pairing.keys) }
        }
        #expect(!WidgetPushSync.apply(response: try pairing.body([toAnotherPhone, otherSeq, garbled]), trust: pairing.trust,
                                      keys: pairing.keys, store: store))
        #expect(store.snapshot() == Self.stored)
    }

    @Test func aMacThisPhoneNeverPairedIsIgnored() throws {
        let pairing = Pairing()
        let slice = try pairing.sealed(Data(Self.golden.replacingOccurrences(of: "mac-a", with: "mac-b").utf8), mac: "mac-b", seq: 1)
        #expect(throws: SealedPush.Failure.unknownMac) { try slice.open(trust: pairing.trust, keys: pairing.keys) }
    }

    @Test func aBoxForAnotherSeqOrMacThanItsEnvelopeIsIgnored() throws {
        let pairing = Pairing()
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        // Sealed and signed as seq 2, but the plaintext says another seq.
        let slice = try pairing.sealed(Data(Self.golden.utf8), seq: 2)
        #expect(!WidgetPushSync.apply(response: try pairing.body([slice]), trust: pairing.trust, keys: pairing.keys, store: store))
    }

    // MARK: Fetch

    @Test func refreshFetchesWithTheReadKeyAndWritesBack() async throws {
        let pairing = Pairing()
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        store.write(merged: Self.stored, push: WidgetPushState())
        let key = try #require(store.pushReadKey(create: true))
        store.setPushEndpoint(WidgetPushEndpoint(base: URL(string: "https://api.example.test")!, device: pairing.phone,
                                                 headers: ["X-Cmux-Build-Space": "dev:tag"]))
        let body = try pairing.body([pairing.sealed(Data(Self.golden.utf8), seq: 1_765_800_000_000)])
        let expected = WidgetPushReadKey.authorization(key)
        let changed = await WidgetPushSync.refresh(store: store, gate: PushTrustGate(trust: pairing.trust, keys: pairing.keys)) { request in
            let ok = request.url?.absoluteString == "https://api.example.test/v1/widget-snapshot/phone-1"
                && request.value(forHTTPHeaderField: "Authorization") == expected
                && request.value(forHTTPHeaderField: "X-Cmux-Build-Space") == "dev:tag"
                && request.httpMethod == "GET"
            return (ok ? body : Data(), HTTPURLResponse(url: request.url!, statusCode: ok ? 200 : 401, httpVersion: nil, headerFields: nil)!)
        }
        #expect(changed)
        #expect(store.snapshot().agents.contains { $0.id == "a1" })
    }

    @Test func aFailedOrSignedOutRefreshKeepsTheStoredSnapshot() async throws {
        let pairing = Pairing()
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        store.write(merged: Self.stored, push: WidgetPushState())
        _ = store.pushReadKey(create: true)
        store.setPushEndpoint(WidgetPushEndpoint(base: URL(string: "https://api.example.test")!, device: pairing.phone))
        let body = try pairing.body([pairing.sealed(Data(Self.golden.utf8), seq: 1_765_800_000_000)])
        struct Offline: Error {}
        let failing: WidgetPushSync.Transport = { _ in throw Offline() }
        #expect(!(await WidgetPushSync.refresh(store: store, gate: PushTrustGate(trust: pairing.trust, keys: pairing.keys), transport: failing)))
        let unauthorized: WidgetPushSync.Transport = { request in
            (body, HTTPURLResponse(url: request.url!, statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        #expect(!(await WidgetPushSync.refresh(store: store, gate: PushTrustGate(trust: pairing.trust, keys: pairing.keys), transport: unauthorized)))
        let fine: WidgetPushSync.Transport = { request in
            (body, HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let signedOut = PushTrustGate(trust: nil, keys: nil, authorized: false)
        #expect(!(await WidgetPushSync.refresh(store: store, gate: signedOut, transport: fine)))
        #expect(store.snapshot() == Self.stored)
    }

    // MARK: Wire forms

    @Test func theReadKeyGoesAsAWidgetAuthorization() throws {
        let key = Data((0..<32).map { UInt8($0) })
        #expect(WidgetPushReadKey.authorization(key) == "Widget AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8")
        #expect(WidgetPushReadKey.hash(key) == PushSeal.base64url(Data(SHA256.hash(data: key))))
        #expect(!WidgetPushReadKey.hash(key).contains("="))
        let store = WidgetStore(blobs: MemoryWidgetBlobStore())
        let made = try #require(store.pushReadKey(create: true))
        #expect(made.count == 32)
        #expect(store.pushReadKey(create: true) == made)
        store.clearPush()
        #expect(store.pushReadKey(create: false) == nil)
    }

    @Test func theContextAndSignedBytesAreTheProtocols() {
        #expect(PushSeal.widgetContext(mac: "mac", phone: "phone", seq: 1_765_800_000_000)
            == Data("cmux-mobile-widget-seal-v1\u{0}mac\u{0}phone\u{0}1765800000000".utf8))
        #expect(SealedWidgetSlice.signedMessage(mac: "mac", phone: "phone", seq: 7, box: "BOX")
            == Data("cmux-mobile-widget-v1\u{0}mac\u{0}phone\u{0}7\u{0}BOX".utf8))
    }
}
