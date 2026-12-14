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
        macListsMailboxSends(macID) && heldSendBox(macID: macID) != nil
    }

    func holdSend(_ send: HeldSend) async -> Bool {
        guard let id = UUID(uuidString: send.promptID) else { return false }
        let reply = PushReply(id: id, mac: send.macID, kind: .completed, sessionId: send.sessionID,
                              action: .text(send.text, attachments: []), createdAt: send.tappedAt)
        while !Task.isCancelled {
            if let state = await mailboxState(of: reply) {
                if let outcome = signedMailboxOutcome(reply, state: state) {
                    let result = outcome.applied ? "applied" : "rejected"
                    log.notice("held send \(send.promptID, privacy: .public) mailbox: \(result, privacy: .public)")
                    return outcome.applied
                }
                if state.state == "expired" { return false }
            }
            if !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)) }
        }
        return false
    }

    private static func wallMs() -> UInt64 {
        UInt64(max(Date().timeIntervalSince1970 * 1000, 0))
    }
}
#endif
