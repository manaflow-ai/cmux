#if os(iOS) && canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
import CmuxMobileNotifications
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "held-send-mailbox")

extension LiveCoordinator: HeldSendMailbox {
    /// The hostd capability a Mac lists when its mailbox applies `send` and `compose` items.
    static let mailboxSendCapability = "mailbox-send-v1"
    /// The Macs that listed ``mailboxSendCapability`` on their last link, kept so a relaunch
    /// while the Mac is away still knows (its capabilities come only over the link).
    static let mailboxSendMacsKey = "cmuxMobile.mailboxSendMacs"

    /// Remembers whether `macID` listed ``mailboxSendCapability`` in its `version` reply.
    static func noteMailboxSends(macID: String, capabilities: Set<String>, defaults: UserDefaults = .standard) {
        var macs = Set(defaults.stringArray(forKey: mailboxSendMacsKey) ?? [])
        let lists = capabilities.contains(mailboxSendCapability)
        guard macs.contains(macID.lowercased()) != lists else { return }
        if lists { macs.insert(macID.lowercased()) } else { macs.remove(macID.lowercased()) }
        defaults.set(macs.sorted(), forKey: mailboxSendMacsKey)
    }

    func macListsMailboxSends(_ macID: String) -> Bool {
        if let capabilities = store.macCapabilities[macID] { return capabilities.contains(Self.mailboxSendCapability) }
        return (UserDefaults.standard.stringArray(forKey: Self.mailboxSendMacsKey) ?? []).contains(macID.lowercased())
    }

    /// The Mac's box key (checked against its pinned identity key) and that pinned key.
    private func heldSendBox(macID: String) -> (boxKey: String, pinned: String?)? {
        guard let pairing, let push = pairing.push, let trust = push.trust(), trust.user == userID,
              trust.phone == pairing.phoneID, let mac = trust.macs[macID.lowercased()] else { return nil }
        let pinned = pairing.pins.key(for: macID)
        guard let boxKey = try? MailboxReply.trustedBoxKey(mac, macID: macID, pinnedIdentity: pinned) else { return nil }
        return (boxKey, pinned)
    }

    func holdsSends(macID: String) -> Bool {
        mailboxAvailable(kind: "send", macListsSendV1: macListsMailboxSends(macID),
                         hasTrustedBoxKey: heldSendBox(macID: macID) != nil)
    }

    func holdSend(_ send: HeldSend) async -> Bool {
        guard let pairing, let box = heldSendBox(macID: send.macID), UUID(uuidString: send.promptID) != nil else { return false }
        let spec = MailboxItemSpec(
            id: send.promptID, mac: send.macID, phone: pairing.phoneID, kind: "send",
            target: MailboxTarget(sessionId: send.sessionID, permissionId: nil, conversationId: nil, tabId: nil, notificationId: nil),
            action: .text(text: send.text, steer: send.steer), approvalJson: nil, nonce: nil,
            issuedAt: UInt64(max(send.tappedAt.timeIntervalSince1970, 0)), lifetimeSecs: nil)
        let item: MailboxSealedItem
        do {
            item = try mailboxBuild(spec: spec, boxKey: box.boxKey, signer: HeldSendSigner(keys: pairing.keys),
                                    now: UInt64(max(Date().timeIntervalSince1970, 0)))
        } catch {
            log.error("held send: mailbox item not built: \(String(describing: error), privacy: .public)")
            return false
        }
        let tracker = MailboxTracker(item: item, pinnedIdentity: box.pinned, hubKnownOld: false, nowMs: Self.wallMs())
        while !Task.isCancelled {
            switch tracker.next(nowMs: Self.wallMs()) {
            case .post(let path, let body):
                if let answer = await api.rawCall("POST", path, body: body) {
                    tracker.onPost(status: answer.status, body: answer.body, nowMs: Self.wallMs())
                } else {
                    tracker.onTransportError(nowMs: Self.wallMs())
                }
            case .poll(let path):
                if let answer = await api.rawCall("GET", path, body: nil) {
                    tracker.onPoll(status: answer.status, body: answer.body, nowMs: Self.wallMs())
                } else {
                    tracker.onTransportError(nowMs: Self.wallMs())
                }
            case .wait(let untilMs):
                let wait = untilMs > Self.wallMs() ? untilMs - Self.wallMs() : 0
                try? await Task.sleep(for: .milliseconds(Int64(clamping: min(max(wait, 250), 60_000))))
            case .done:
                let state = tracker.state()
                log.notice("held send \(send.promptID, privacy: .public) mailbox: \(String(describing: state), privacy: .public)")
                return mailboxSendSettled(state: state) ?? false
            }
        }
        return false
    }

    private static func wallMs() -> UInt64 {
        UInt64(max(Date().timeIntervalSince1970 * 1000, 0))
    }
}

/// The phone identity key, signing a mailbox item (raw `r || s`, no prompt).
private final class HeldSendSigner: MailboxSigner, @unchecked Sendable {
    let keys: PhoneKeys
    init(keys: PhoneKeys) { self.keys = keys }

    func sign(message: Data) throws -> Data {
        do { return try keys.signIdentity(message) } catch {
            throw MailboxSignError.Failed(message: String(describing: error))
        }
    }
}
#endif
