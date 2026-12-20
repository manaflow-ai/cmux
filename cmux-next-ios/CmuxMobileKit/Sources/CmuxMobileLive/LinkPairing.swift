import enum CmuxMobileDesign.CmuxMobileDevice
import CmuxMobileAgentChat
import enum CmuxMobileModel.UserFacingError
import CmuxMobileNotifications
import CmuxMobileTransport
import CryptoKit
import Foundation

/// The first channel of every link (cmux-mobile-host `pairing.rs`, verify/phone-approvals.md):
/// the phone proves its identity key; the Mac serves the link only when the
/// user allowed this phone there, and asks them the first time.
public struct LinkPairing: Sendable {
    public let keys: PhoneKeys
    /// The phone's link device id (the backend stamps it on every signal).
    public let phoneID: String
    /// What the Mac's prompt calls this phone.
    public let name: String

    /// The Macs this phone pinned (first pairing); a Mac that cannot prove its
    /// pinned key is refused `mac_identity_changed`.
    public let pins: MacPins

    /// The push key and the Macs' trust record, shared with the notification
    /// service extension (PROTOCOL.md "Keys at pairing"); nil when the build
    /// has no shared keychain group (or in tests): pushes stay unsealed.
    public let push: PushKeys?

    /// This app's bundle id, sent with `auth` as `bundleId` (PROTOCOL.md "Pairing"): a tagged dev
    /// Mac pairs its own tag's phone app (`dev.cmux.mobile.<tag>`) without its Allow prompt
    /// (SECURITY.md "Dev auto-approve"). Every other Mac ignores it. Nil sends none.
    public var bundleID: String? = Bundle.main.bundleIdentifier

    // Network exchange and the Mac's Allow prompt have different budgets.
    static let defaultHandshakeTimeout: Duration = .seconds(15)
    /// The Mac holds a pairing ask for 30 minutes (hostd `APPROVAL_WAIT`), and its prompt does not
    /// expire: the phone waits a little longer, so an Allow given any time in that window lets it in
    /// at once with nothing more to do on the phone, and the phone never asks again by itself.
    static let defaultApprovalTimeout: Duration = .seconds(30 * 60 + 30)
    /// Channels opened behind auth may wait for both the proof and the Allow prompt.
    public static let authorizationTimeout = defaultHandshakeTimeout + defaultApprovalTimeout
    var handshakeTimeout: Duration = defaultHandshakeTimeout
    var approvalTimeout: Duration = defaultApprovalTimeout
    private let clockNow: @Sendable () -> Duration

    public init(keys: PhoneKeys, phoneID: String, name: String, pins: MacPins = .standard, push: PushKeys? = nil) {
        self.init(keys: keys, phoneID: phoneID, name: name, pins: pins, push: push, clock: ContinuousClock())
    }

    init<C: Clock<Duration>>(keys: PhoneKeys, phoneID: String, name: String, pins: MacPins,
                             push: PushKeys?, clock: C) {
        self.keys = keys
        self.phoneID = phoneID
        self.name = name
        self.pins = pins
        self.push = push
        let start = clock.now
        self.clockNow = { start.duration(to: clock.now) }
    }

    /// What the phone says when a paired Mac's identity changed.
    public static let identityChanged = String(localized: """
        This Mac's identity changed, so this \(CmuxMobileDevice.name) won't connect: it may not be your Mac. \
        If you reinstalled cmux or replaced the Mac, remove it in Settings → Devices, then let it add itself again.
        """)

    /// Where pairing with the linked Mac stands.
    public enum State: Equatable, Sendable {
        case idle
        /// The Mac holds this phone while its app decides by itself (`{"pending":true,"asked":false}`):
        /// a paired phone while the Mac's list loads, a tagged dev Mac's own phone. The link waits as
        /// for an answer, and nothing asks the person: no "Approve this iPhone".
        case held(mac: String)
        /// The Mac shows "Allow … to connect?"; the link waits for the answer.
        case waiting(mac: String)
        /// The same, after this phone replaced an unreadable stored key (the
        /// Mac asks again because the key is new).
        case waitingAfterNewKeys(mac: String)
        case paired
        /// The user refused this phone on the Mac.
        case denied(mac: String)
        case failed(String)

        /// The link waits on the Mac's pairing answer (held, or its person asked): its channels wait
        /// behind `auth`, so their own deadlines do not run.
        public var isWaiting: Bool {
            switch self {
            case .held, .waiting, .waitingAfterNewKeys: true
            default: false
            }
        }

        /// The Mac is asking its person about this phone: "Approve this iPhone on …".
        public var asksPerson: Bool {
            switch self {
            case .waiting, .waitingAfterNewKeys: true
            default: false
            }
        }
    }

    /// What the phone says for a refusal `code` from the Mac's `auth`.
    public static func refusalText(_ error: LinkError) -> String {
        if let availability = error.pairingAvailabilitySentence {
            return availability
        }
        switch error.code {
        case "timeout": "nobody answered the Mac's prompt. Retry, then allow this \(CmuxMobileDevice.name) on the Mac"
        case "rate_limited": "the Mac asked about this \(CmuxMobileDevice.name) recently: \(error.message)"
        case "busy": "the Mac is already pairing this \(CmuxMobileDevice.name)"
        case "mac_identity_changed": identityChanged
        case "unavailable": "the Mac isn't ready to pair. Retry in a moment"
        // Never a raw code or an unreadable message (LinkError's display mapping).
        default: error.displayReason
        }
    }

    /// Said when pairing fails with an error that has no sentence of its own.
    static let pairingFailed = "The Mac couldn't pair with this \(CmuxMobileDevice.name). Try again."

    /// When the phone asks the Mac again by itself after `auth` refused it on a live link.
    ///
    /// A refusal used to stand until the person tapped Retry, and the Mac only asks while a phone
    /// asks: a refusal from a Mac that was not ready (its paired list not loaded yet, its identity
    /// key read from the wrong store, a prompt nobody answered) left the phone dark until the Mac
    /// app restarted (2026-11-03). Every attempt still proves both keys; a retry trusts nothing the
    /// first one did not. Nil: wait for the person (they refused this phone on the Mac).
    public static func retryDelay(after code: String, attempt: Int) -> Duration? {
        let refusal = LinkError(code: code, message: "")
        guard refusal.pairingAvailabilitySentence == nil else { return nil }
        switch code {
        // The person refused this phone on the Mac.
        case "denied": return nil
        // This host proved another identity than the one pinned, or answered for another Mac, or
        // the exchange itself was malformed: asking again on the same link cannot change that, and
        // the warning stays up. A new link (foreground, network change, Retry) pairs from the start.
        case "mac_identity_changed", "bad_mac_proof", "wrong_mac", "bad_request", "unpaired": return nil
        // The Mac asks about one phone a few times per 10 minutes; asking sooner is refused again.
        case "rate_limited": return .seconds(60)
        // Nobody answered the Mac's prompt in its whole wait (30 minutes): the request still waits
        // in the Mac's Settings > Mobile. The phone asks again when the person opens that Mac
        // (`LiveCoordinator.showing(macIDs:)`) or on a new link, never on a timer.
        case "timeout": return nil
        default:
            let backoff = [1, 2, 4, 8, 15]
            return .seconds(attempt < backoff.count ? backoff[max(attempt, 0)] : 30)
        }
    }

    /// Compatibility and plan gates cannot be fixed by asking the same Mac
    /// again. Keep the code-only overload for existing callers and tests.
    public static func retryDelay(after error: LinkError, attempt: Int) -> Duration? {
        guard error.pairingAvailabilitySentence == nil else { return nil }
        return retryDelay(after: error.code, attempt: attempt)
    }

    /// What pairing found.
    public enum Outcome: Equatable, Sendable {
        /// Paired: this Mac's device id, for approvals.
        case paired(macDevice: String)
        /// An older Mac without pairing: links work as before, Allow stays on the Mac.
        case legacy
        case refused(LinkError)
    }

    /// An `auth` channel this phone opened, before its challenge is answered.
    public struct Opened: Sendable {
        let channel: any LinkChannel
        let identity: String
        let approval: String
        /// This phone's nonce for the Mac's identity proof.
        let macNonce: String
        /// Whether this `auth` sent the push key (the Mac then proves its box key).
        var sentPushKey = false

        /// Abandons it (the link moved on before the challenge was answered).
        public func close() async { await channel.close(code: "eof", reason: "") }
    }

    /// Opens `auth` on `link`. It costs no round trip, and the Mac holds the
    /// channels the phone opens after it until it passes, so the rest of the
    /// link opens right behind it.
    public func open(link: any MacLink, macID: String? = nil) async -> Result<Opened, LinkError> {
        do {
            let (identity, approval) = try keys.publicKeys()
            let macNonce = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            var args = [
                "identityKey": identity, "approvalKey": approval, "name": String(name.prefix(64)), "action": "pair",
                "macNonce": macNonce,
            ]
            let pushArgs = macID.flatMap { pushKeyArgs(mac: $0) }
            if let pushArgs { args.merge(pushArgs) { a, _ in a } }
            if let bundleID, !bundleID.isEmpty { args["bundleId"] = bundleID }
            let channelArgs = args
            let channel = try await LinkDeadline.run(
                timeout: handshakeTimeout,
                operation: { try await link.openChannel(service: "auth", args: channelArgs) },
                onDiscard: { await $0.close(code: "eof", reason: "pairing expired") }
            )
            var opened = Opened(channel: channel, identity: identity, approval: approval, macNonce: macNonce)
            opened.sentPushKey = pushArgs != nil
            return .success(opened)
        } catch let error as LinkError {
            return .failure(error)
        } catch {
            return .failure(LinkError(code: "pairing", message: UserFacingError.message(error, fallback: Self.pairingFailed)))
        }
    }

    /// Runs `auth` on `link`. `onWaiting` fires once if the Mac asks its person about this phone
    /// (``asksPerson(_:)``), never while the Mac only holds the phone as it decides by itself.
    public func run(link: any MacLink, macID: String, onHeld: @MainActor @Sendable () -> Void = {},
                    onWaiting: @MainActor @Sendable () -> Void) async -> Outcome {
        await finish(await open(link: link, macID: macID), macID: macID, onHeld: onHeld, onWaiting: onWaiting)
    }

    /// The bytes the identity key signs to vouch for the push key.
    public static func pushKeyMessage(mac: String, phone: String, pushKey: String) -> Data {
        PushSeal.joined("cmux-mobile-push-key-v1", [mac, phone, pushKey])
    }

    /// `pushKey` and `pushKeySignature` for `auth` to `mac`; nil without a push key.
    func pushKeyArgs(mac: String) -> [String: String]? {
        guard let push, let user = keys.userID, let key = try? push.publicKey(user: user) else { return nil }
        let hex = PushSignature.hex(key)
        guard let signature = try? keys.signIdentity(Self.pushKeyMessage(mac: mac, phone: phoneID, pushKey: hex)) else { return nil }
        return ["pushKey": hex, "pushKeySignature": PushSignature.hex(signature)]
    }

    /// The bytes the Mac's identity key signs to vouch for its box key.
    public static func boxKeyMessage(mac: String, boxKey: String) -> Data {
        PushSeal.joined("cmux-mobile-mac-box-v1", [mac, boxKey])
    }

    /// The Mac's box key from a challenge, when `identityKey` (proven in this
    /// `auth`, or pinned) signed it and it is a P-256 point; nil otherwise.
    static func boxKey(_ value: JSONValue, mac: String, identityKey: String?) -> String? {
        guard let identityKey, let box = value["macBoxKey"]?.stringValue?.lowercased(), let signature = value["macBoxSignature"]?.stringValue,
              let bytes = PushSignature.hexData(box), (try? P256.KeyAgreement.PublicKey(x963Representation: bytes)) != nil,
              PushSignature.verify(key: identityKey, signature: signature, message: boxKeyMessage(mac: mac, boxKey: box)) else { return nil }
        return box
    }

    /// Answers the challenge on an `auth` channel from ``open(link:)``.
    /// `onHeld` fires once if the Mac first only holds this phone (``State/held(mac:)``), before any
    /// `onWaiting`.
    public func finish(_ auth: Result<Opened, LinkError>, macID: String, onHeld: @MainActor @Sendable () -> Void = {},
                       onWaiting: @MainActor @Sendable () -> Void) async -> Outcome {
        let opened: Opened
        switch auth {
        case .success(let value): opened = value
        case .failure(let error): return .refused(error)
        }
        let (channel, identity, approval) = (opened.channel, opened.identity, opened.approval)
        defer { Task { await channel.close(code: "eof", reason: "") } }
        let pinned = pins.key(for: macID)
        /// The key this Mac proved in this `auth`, pinned once the Mac lets this phone in.
        var proven: String?
        /// The box key that key vouched for (sealed replies go to it), and its signature.
        var boxKey: String?
        var boxSignature: String?
        var waitingForApproval = false
        /// The Mac said its person is asked: "Approve this iPhone on …" (once).
        var personAsked = false
        var deadline = clockNow() + handshakeTimeout
        do {
            while true {
                guard let frame = try await exchange(channel, until: deadline, approval: waitingForApproval,
                                                     operation: { try await channel.receive() }) else {
                    let closed = channel.closedBy ?? LinkError(code: "closed", message: "The Mac closed pairing")
                    // A Mac with no `auth` cannot prove a pinned key either.
                    if closed.code == "unknown_service", pinned != nil { return .refused(Self.changed) }
                    return closed.code == "unknown_service" ? .legacy : .refused(closed)
                }
                let value = try JSONDecoder().decode(JSONValue.self, from: frame)
                if value["ok"] == .bool(true) {
                    if pinned != nil, proven == nil { return .refused(Self.changed) }
                    if pinned == nil, let proven { pins.pin(proven, for: macID) }
                    // The service extension opens this Mac's sealed pushes with the push key
                    // this `auth` sent, checked against the pinned identity key.
                    if let push, let user = keys.userID, let identity = proven ?? pinned {
                        push.trust(mac: macID, identityKey: identity, boxKey: opened.sentPushKey ? boxKey : nil,
                                   boxSignature: boxSignature, user: user, phone: phoneID)
                    }
                    return .paired(macDevice: macID)
                }
                if value["pending"] == .bool(true) {
                    // Repeated pending frames never extend the approval deadline. A held phone
                    // waits as long as an asked one: the Mac decides within its own wait.
                    let asked = Self.asksPerson(value)
                    if !waitingForApproval {
                        waitingForApproval = true
                        deadline = clockNow() + approvalTimeout
                        if !asked { await onHeld() }
                    }
                    if !personAsked, asked {
                        personAsked = true
                        await onWaiting()
                    }
                    continue
                }
                guard let nonce = value["challenge"]?.stringValue, let mac = value["mac"]?.stringValue else {
                    return .refused(LinkError(code: "bad_request", message: "The Mac sent an unknown pairing step"))
                }
                // The challenge names the Mac this phone dialed, or it signs nothing.
                guard mac == macID else {
                    return .refused(LinkError(code: "wrong_mac", message: "The Mac answered with another device id"))
                }
                // The Mac's identity key: its proof must hold, and match the pin.
                switch Self.check(value, mac: mac, phone: phoneID, macNonce: opened.macNonce, challenge: nonce, pinned: pinned) {
                case .proven(let key):
                    proven = key
                case .unproven: break
                case .refused(let error): return .refused(error)
                }
                boxKey = Self.boxKey(value, mac: mac, identityKey: proven)
                boxSignature = boxKey == nil ? nil : value["macBoxSignature"]?.stringValue?.lowercased()
                let payload = LinkAuthPayload(mac: mac, phone: phoneID, nonce: nonce, identityKey: identity,
                                              approvalKey: approval, action: "pair")
                let signature = try keys.signIdentity(payload.message)
                let reply: [String: JSONValue] = ["signature": .string(ApprovalPayload.hex(signature))]
                let bytes = try JSONEncoder().encode(JSONValue.object(reply))
                try await exchange(channel, until: deadline, approval: waitingForApproval,
                                   operation: { try await channel.send(bytes) })
            }
        } catch let error as LinkError {
            return .refused(error)
        } catch {
            return .refused(LinkError(code: "pairing", message: UserFacingError.message(error, fallback: Self.pairingFailed)))
        }
    }

    static let changed = LinkError(code: "mac_identity_changed", message: identityChanged)

    /// Whether a `pending` frame says the Mac asks its person about this phone (hostd `pairing.rs`).
    /// `{"pending":true,"asked":false}`: the Mac holds the phone while its app decides, and may let
    /// it in by itself (a paired phone reconnecting while the Mac's list loads, a tagged dev Mac's own
    /// phone): nothing for the person to do, so no "Approve this iPhone" (Aziz, 2026-12-09: "it
    /// disappears after a few secs ... it's showing the wrong loading state"). `asked: true`, or a Mac
    /// from before `asked` that says only `pending`: the person is asked.
    public static func asksPerson(_ pending: JSONValue) -> Bool {
        pending["asked"] != .bool(false)
    }

    /// What a challenge says about the Mac's identity.
    enum MacProof: Equatable {
        /// It proved this key.
        case proven(String)
        /// An older Mac that sends no key, and none is pinned.
        case unproven
        case refused(LinkError)
    }

    /// Checks the challenge's `macKey` / `macSignature` against this phone's nonce and the pin.
    static func check(_ value: JSONValue, mac: String, phone: String, macNonce: String, challenge: String,
                      pinned: String?) -> MacProof {
        guard let key = value["macKey"]?.stringValue, let signature = value["macSignature"]?.stringValue else {
            return pinned == nil ? .unproven : .refused(changed)
        }
        let message = MacPins.proofMessage(mac: mac, phone: phone, phoneNonce: macNonce, challenge: challenge)
        guard MacPins.verify(key: key, signature: signature, message: message) else {
            return .refused(pinned == nil ? LinkError(code: "bad_mac_proof", message: "The Mac's identity proof is invalid") : changed)
        }
        if let pinned, pinned != key.lowercased() { return .refused(changed) }
        return .proven(key.lowercased())
    }

    /// "Remove This iPhone from My Macs": asks the Mac to forget this phone (best effort, over a live link).
    public func unpair(link: any MacLink, macID: String) async {
        let deadline = clockNow() + handshakeTimeout
        guard let (identity, approval) = try? keys.publicKeys(),
              let channel = try? await LinkDeadline.run(
                timeout: handshakeTimeout,
                operation: { try await link.openChannel(service: "auth", args: [
                    "identityKey": identity, "approvalKey": approval, "name": "", "action": "unpair",
                ]) },
                onDiscard: { await $0.close(code: "eof", reason: "unpair expired") }
              ) else { return }
        defer { Task { await channel.close(code: "eof", reason: "") } }
        guard let frame = try? await exchange(channel, until: deadline, operation: { try await channel.receive() }), let value = try? JSONDecoder().decode(JSONValue.self, from: frame),
              let nonce = value["challenge"]?.stringValue, value["mac"]?.stringValue == macID else { return }
        let payload = LinkAuthPayload(mac: macID, phone: phoneID, nonce: nonce, identityKey: identity,
                                      approvalKey: approval, action: "unpair")
        guard let signature = try? keys.signIdentity(payload.message),
              let reply = try? JSONEncoder().encode(JSONValue.object(["signature": .string(ApprovalPayload.hex(signature))]))
        else { return }
        do {
            try await exchange(channel, until: deadline, operation: { try await channel.send(reply) })
            _ = try await exchange(channel, until: deadline, operation: { try await channel.receive() })
        } catch { return }
    }

    /// Deadline/cancellation closes this auth channel, unblocking its reader.
    /// Network silence must not be mistaken for an unanswered human prompt.
    private func exchange<Value: Sendable>(
        _ channel: any LinkChannel, until deadline: Duration, approval: Bool = false,
        operation: @escaping @Sendable () async throws -> Value
    ) async throws -> Value {
        try await LinkDeadline.run(
            timeout: deadline - clockNow(),
            timeoutError: LinkError(code: approval ? "timeout" : "reply_timeout",
                                   message: "pairing reply timed out"),
            operation: operation,
            onCancel: { await channel.close(code: "eof", reason: "pairing ended") }
        )
    }
}
