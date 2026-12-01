#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
import CmuxMobileNotifications
import Foundation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "prompt-mailbox")

/// Settings > Composer > Send While Mac Is Away (`SettingsStore.sendWhileMacAway`): off by default
/// until tried on a real phone.
enum SendWhileMacAway {
    static let key = "cmuxMobile.settings.sendWhileMacAway"

    static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: key)
    }
}

/// What sealing and posting a held prompt to one Mac needs, read at each handoff.
struct HeldPromptContext {
    let mac: String
    let phone: String
    /// The Mac's box key, checked against its pinned identity key.
    let boxKey: String
    let pinnedIdentity: String?
    let signer: any MailboxSigner
    let api: LiveAPI
}

/// The phone identity key (Secure Enclave) as the Rust mailbox's signer.
final class PhoneIdentitySigner: MailboxSigner, @unchecked Sendable {
    private let keys: PhoneKeys

    init(keys: PhoneKeys) {
        self.keys = keys
    }

    func sign(message: Data) throws -> Data {
        do {
            return try keys.signIdentity(message)
        } catch {
            throw MailboxSignError.Failed(message: String(describing: error))
        }
    }
}

/// One Mac's chat prompts held by cmux's server while the Mac can't be reached (PROTOCOL.md
/// "Store and forward"; design: `cmux-next-ios/verify/send-via-server.md`). Each chat's outbox
/// (Rust `ChatPromptOutbox.nextHandoff`) decides what goes; this seals it with `mailboxBuild`
/// (the phone's identity key signs, the Mac's box key seals), posts it and follows it with the
/// Rust `MailboxTracker` until the Mac's signed outcome, then reports it. When the link comes back,
/// every held prompt is asked about at once, not at its next 30 s poll.
@MainActor
final class PromptMailbox {
    enum Settled: Equatable {
        /// The post never reached the server: the prompt waits for the link.
        case notPosted
        case outcome(ChatHeldOutcome)
    }

    private struct Entry {
        let tracker: MailboxTracker
        let mac: String
        let api: LiveAPI
        let settled: @MainActor (Settled) -> Void
        var task: Task<Void, Never>?
    }

    private let context: @MainActor () -> HeldPromptContext?
    private var entries: [String: Entry] = [:]
    private var linkUp = false

    init(context: @escaping @MainActor () -> HeldPromptContext?) {
        self.context = context
    }

    /// Whether a prompt can go this way now: the setting is on, the Mac listed `mailbox-send-v1`
    /// and its box key checks against the pinned identity key.
    func available() -> Bool {
        context() != nil
    }

    /// The link's state: coming back, every held prompt is asked about now.
    func link(up: Bool) {
        defer { linkUp = up }
        guard up, !linkUp else { return }
        for id in entries.keys { start(id, pollFirst: true) }
    }

    /// Seals `text` as the `send` item `promptID` for `sessionID`, posts it and follows it.
    func hold(promptID: String, sessionID: String, text: String, steer: Bool,
              settled: @escaping @MainActor (Settled) -> Void) {
        guard entries[promptID] == nil else { return }
        guard let context = context() else { return settled(.notPosted) }
        let now = UInt64(max(Date().timeIntervalSince1970, 0))
        let spec = MailboxItemSpec(
            id: promptID, mac: context.mac, phone: context.phone, kind: "send",
            target: MailboxTarget(sessionId: sessionID, permissionId: nil, conversationId: nil, tabId: nil, notificationId: nil),
            action: .text(text: text, steer: steer), approvalJson: nil, nonce: try? mailboxNewNonce(),
            issuedAt: now, lifetimeSecs: mailboxLifetimeCap(kind: "send"))
        let item: MailboxSealedItem
        do {
            item = try mailboxBuild(spec: spec, boxKey: context.boxKey, signer: context.signer, now: now)
        } catch {
            log.error("held prompt not sealed: \(String(describing: error), privacy: .public)")
            return settled(.notPosted)
        }
        let tracker = MailboxTracker(item: item, pinnedIdentity: context.pinnedIdentity, hubKnownOld: false, nowMs: Self.nowMs())
        entries[promptID] = Entry(tracker: tracker, mac: context.mac, api: context.api, settled: settled)
        start(promptID, pollFirst: false)
    }

    private func start(_ id: String, pollFirst: Bool) {
        entries[id]?.task?.cancel()
        entries[id]?.task = Task { [weak self] in await self?.drive(id, pollFirst: pollFirst) }
    }

    private func drive(_ id: String, pollFirst: Bool) async {
        var pollFirst = pollFirst
        while !Task.isCancelled, let entry = entries[id] {
            let now = Self.nowMs()
            var step = entry.tracker.next(nowMs: now)
            if pollFirst, case .wait = step {
                step = .poll(path: "/v1/devices/\(entry.mac)/mailbox/\(id)")
            }
            pollFirst = false
            switch step {
            case .post(let path, let body):
                let answer = await entry.api.mailboxRequest("POST", path, body: body)
                guard !Task.isCancelled else { return }
                if let answer {
                    entry.tracker.onPost(status: answer.status, body: answer.body, nowMs: Self.nowMs())
                } else {
                    entry.tracker.onTransportError(nowMs: Self.nowMs())
                }
            case .poll(let path):
                let answer = await entry.api.mailboxRequest("GET", path, body: nil)
                guard !Task.isCancelled else { return }
                if let answer {
                    entry.tracker.onPoll(status: answer.status, body: answer.body, nowMs: Self.nowMs())
                } else {
                    entry.tracker.onTransportError(nowMs: Self.nowMs())
                }
            case .wait(let until):
                try? await Task.sleep(for: .milliseconds(Int64(clamping: until > now ? until - now : 0)))
            case .done:
                return finish(id)
            }
            if case .full = entry.tracker.state() {
                // The server holds as many as it takes for this Mac and phone: try again later.
                try? await Task.sleep(for: .seconds(30))
                guard !Task.isCancelled else { return }
                entry.tracker.retry(nowMs: Self.nowMs())
            }
        }
    }

    private func finish(_ id: String) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        let settled: Settled
        switch entry.tracker.state() {
        case .applied: settled = .outcome(.delivered)
        // `replayed`: another copy used it first, so it may have run.
        case .rejected(let reason): settled = .outcome(reason == "replayed" ? .unconfirmed : .refused)
        case .expired: settled = .outcome(.expired)
        case .notConfirmed: settled = .outcome(.unconfirmed)
        case .failed, .full: settled = entry.tracker.seq() == nil && !entry.tracker.delivered() ? .notPosted : .outcome(.unconfirmed)
        case .posting: settled = .notPosted
        case .queued: settled = .outcome(.unconfirmed)
        }
        log.info("held prompt settled: \(String(describing: settled), privacy: .public)")
        entry.settled(settled)
    }

    private static func nowMs() -> UInt64 {
        UInt64(max(Date().timeIntervalSince1970 * 1000, 0))
    }
}

extension LiveAPI {
    /// A request the Rust mailbox tracker made (`path` from `/`, a JSON object body): its status
    /// and body as the tracker reads them; nil when no answer came.
    func mailboxRequest(_ method: String, _ path: String, body: String?) async -> (status: UInt16, body: String)? {
        let route = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let object = body.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        // One return after the do/catch: a tuple returned from an awaiting do and its catch loses
        // its first element at -O (swiftlang/swift#92698).
        let answer: (status: UInt16, body: String)?
        do {
            let data = try await call(method, route, body: object)
            answer = (200, String(decoding: data, as: UTF8.self))
        } catch let failure as Failure {
            let error = ["error": ["code": failure.code, "message": failure.message]]
            let text = (try? JSONSerialization.data(withJSONObject: error)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            answer = (UInt16(clamping: failure.status), text)
        } catch {
            answer = nil
        }
        return answer
    }
}

extension LiveCoordinator {
    /// The held-prompt mailbox of the Mac `macID`'s chats.
    func promptMailbox(macID: String) -> PromptMailbox {
        PromptMailbox { [weak self] in self?.heldPromptContext(macID: macID) }
    }

    /// What a held prompt to `macID` needs, or nil when one can't go: the setting is off, the Mac
    /// did not list `mailbox-send-v1` on its last link, or no box key checks against its pin.
    func heldPromptContext(macID: String) -> HeldPromptContext? {
        guard SendWhileMacAway.enabled(),
              store.macCapabilities[macID]?.contains("mailbox-send-v1") == true,
              let pairing, let push = pairing.push, let trust = push.trust(), trust.user == userID,
              trust.phone == pairing.phoneID, let mac = trust.macs[macID.lowercased()]
        else { return nil }
        let pinned = pairing.pins.key(for: macID)
        guard let box = try? MailboxReply.trustedBoxKey(mac, macID: macID, pinnedIdentity: pinned) else { return nil }
        return HeldPromptContext(mac: macID, phone: pairing.phoneID, boxKey: box, pinnedIdentity: pinned,
                                 signer: PhoneIdentitySigner(keys: pairing.keys), api: api)
    }
}
#endif
