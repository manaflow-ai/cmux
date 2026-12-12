import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The phone says "Approve this iPhone" only when the Mac asks its person about it (hostd
/// `pairing.rs`): `{"pending":true,"asked":false}` holds it while the Mac's app decides by itself,
/// as for a paired phone reconnecting to a Mac app that just started (Aziz, 2026-12-09: the banner
/// "disappears after a few secs ... it's showing the wrong loading state").
@Suite(.timeLimit(.minutes(1))) struct PairingHeldTests {
    static func pairing() -> LinkPairing {
        let keys = PhoneKeys(userID: "u1", service: "test.held.\(UUID())", store: MemorySecretStore(), enclave: false)
        return LinkPairing(keys: keys, phoneID: MacPinTests.phone, name: "iPhone", pins: MacPins(file: nil))
    }

    /// The Mac's challenge (no identity proof, nothing pinned), then `frames`, then nothing.
    final class Script: LinkChannel, @unchecked Sendable { // crash-allow: lock-guarded
        let id: UInt32 = 1
        private let lock = NSLock()
        private var frames: [Data]
        init(_ frames: [String]) {
            self.frames = ([#"{"challenge":"n0","mac":"\#(MacPinTests.mac)"}"#] + frames).map { Data($0.utf8) }
        }
        func send(_ data: Data) async throws {}
        func receive() async throws -> Data? { lock.withLock { frames.isEmpty ? nil : frames.removeFirst() } }
        func close(code: String, reason: String) async {}
    }

    @MainActor final class Asks {
        var count = 0
    }

    /// Runs pairing over `frames`; how many times the phone said "the Mac asks", and the outcome.
    static func run(_ frames: [String]) async -> (asked: Int, outcome: LinkPairing.Outcome) {
        let asks = await Asks()
        let opened = LinkPairing.Opened(channel: Script(frames), identity: "04aa", approval: "04bb", macNonce: MacPinTests.phoneNonce)
        let outcome = await pairing().finish(.success(opened), macID: MacPinTests.mac) { asks.count += 1 }
        return (await asks.count, outcome)
    }

    /// The frame mapping: held is no ask; asked, and a Mac from before `asked`, are.
    @Test func whichPendingFramesAskThePerson() throws {
        func frame(_ text: String) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) }
        #expect(!LinkPairing.asksPerson(try frame(#"{"pending":true,"asked":false}"#)))
        #expect(LinkPairing.asksPerson(try frame(#"{"pending":true,"asked":true}"#)))
        #expect(LinkPairing.asksPerson(try frame(#"{"pending":true}"#)))
    }

    /// A paired phone held while its Mac's app lets it back in: never "Approve this iPhone".
    @Test func aHeldPhoneThatIsLetInIsNeverAsked() async {
        let result = await Self.run([#"{"pending":true,"asked":false}"#, #"{"ok":true}"#])
        #expect(result.asked == 0)
        #expect(result.outcome == .paired(macDevice: MacPinTests.mac))
    }

    /// A phone the Mac asks about (new, or removed and asking again): asked once, however many frames.
    @Test func aPhoneTheMacAsksAboutIsAskedOnce() async {
        let result = await Self.run([#"{"pending":true,"asked":false}"#, #"{"pending":true,"asked":true}"#,
                                     #"{"pending":true,"asked":true}"#, #"{"ok":true}"#])
        #expect(result.asked == 1)
        #expect(result.outcome == .paired(macDevice: MacPinTests.mac))
    }

    /// A Mac from before `asked` says only `pending` when it asks: asked, as before.
    @Test func anOlderMacsPendingStillAsks() async {
        let result = await Self.run([#"{"pending":true}"#, #"{"ok":true}"#])
        #expect(result.asked == 1)
    }

    /// A held phone hears `onHeld` once, before any ask; an older Mac's plain `pending` holds nothing.
    @Test func aHeldPhoneIsHeldOnceBeforeAnyAsk() async {
        @MainActor final class Log { var said: [String] = [] }
        let log = await Log()
        let opened = LinkPairing.Opened(channel: Script([#"{"pending":true,"asked":false}"#, #"{"pending":true,"asked":false}"#,
                                                         #"{"pending":true,"asked":true}"#, #"{"ok":true}"#]),
                                        identity: "04aa", approval: "04bb", macNonce: MacPinTests.phoneNonce)
        _ = await Self.pairing().finish(.success(opened), macID: MacPinTests.mac,
                                        onHeld: { log.said.append("held") }, onWaiting: { log.said.append("asked") })
        #expect(await log.said == ["held", "asked"])
        let older = await Log()
        let plain = LinkPairing.Opened(channel: Script([#"{"pending":true}"#, #"{"ok":true}"#]),
                                       identity: "04aa", approval: "04bb", macNonce: MacPinTests.phoneNonce)
        _ = await Self.pairing().finish(.success(plain), macID: MacPinTests.mac,
                                        onHeld: { older.said.append("held") }, onWaiting: { older.said.append("asked") })
        #expect(await older.said == ["asked"])
    }
}
