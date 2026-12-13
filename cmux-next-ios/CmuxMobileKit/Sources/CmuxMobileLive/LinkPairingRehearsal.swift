#if DEBUG
import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation

/// DEBUG only: plays a Mac's `auth` answers, at their times, through the phone's own
/// ``LinkPairing/finish(_:macID:onHeld:onWaiting:)``, so a simulator scene shows what the phone says while a
/// Mac holds it or asks its person (PairingLaunchBannerUITests, `-cmux-mobile-demo pairing-*`). The
/// Mac's challenge carries no identity proof and nothing is pinned, as for an older Mac; the phone
/// signs with throwaway keys in memory.
public enum LinkPairingRehearsal {
    /// One answer of the Mac, `after` the one before it.
    public struct Step: Sendable {
        public let after: Duration
        public let frame: String

        public init(after: Duration, _ frame: String) {
            self.after = after
            self.frame = frame
        }
    }

    /// Runs pairing against `steps` (after the Mac's challenge). After the last step the Mac says
    /// nothing more: the phone keeps waiting, as on a prompt nobody answered yet.
    @discardableResult
    public static func play(_ steps: [Step], macID: String, onHeld: @MainActor @Sendable @escaping () -> Void = {},
                            onWaiting: @MainActor @Sendable @escaping () -> Void) async -> LinkPairing.Outcome {
        let keys = PhoneKeys(userID: "rehearsal", service: "dev.cmux.mobile.rehearsal.\(UUID().uuidString)",
                             store: MemorySecretStore(), enclave: false)
        let pairing = LinkPairing(keys: keys, phoneID: "rehearsal-phone", name: "iPhone", pins: MacPins(file: nil))
        let challenge = Step(after: .zero, #"{"challenge":"rehearsal","mac":"\#(macID)"}"#)
        let opened = LinkPairing.Opened(channel: Channel([challenge] + steps), identity: "04aa", approval: "04bb",
                                        macNonce: "rehearsal-nonce")
        return await pairing.finish(.success(opened), macID: macID, onHeld: onHeld, onWaiting: onWaiting)
    }

    private final class Channel: LinkChannel, @unchecked Sendable { // crash-allow: lock-guarded
        let id: UInt32 = 1
        private let lock = NSLock()
        private var steps: [Step]

        init(_ steps: [Step]) { self.steps = steps }

        func send(_ data: Data) async throws {}

        func receive() async throws -> Data? {
            guard let step = lock.withLock({ steps.isEmpty ? nil : steps.removeFirst() }) else {
                try await Task.sleep(for: .seconds(3600))
                return nil
            }
            try await Task.sleep(for: step.after)
            return Data(step.frame.utf8)
        }

        func close(code: String, reason: String) async {}
    }
}
#endif
