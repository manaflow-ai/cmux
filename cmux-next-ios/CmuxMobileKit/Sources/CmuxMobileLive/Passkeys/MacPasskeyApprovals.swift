#if DEBUG
import CmuxMobileTransport
import Foundation
import Observation
import OSLog

private let log = Logger(subsystem: "dev.cmux.mobile", category: "passkeys")

/// Passkey requests of the Macs' browsers, asked on this phone.
///
/// A Mac's host sends a request on the `passkey-approval` service after its person chose "Use
/// iPhone"; ``current`` is the one the sheet shows. A yes makes the answer on this phone and sends it
/// back on the channel the request came on. A request leaves, and its sheet with it, when the Mac
/// takes it back, its channel or link ends, or its time is over; an answer made meanwhile is dropped.
///
/// Nothing but the sheet's buttons calls ``approve()``. Challenges and answers are never logged.
@MainActor
@Observable
public final class MacPasskeyApprovals {
    /// The `passkey-approval` service of the Mac's host.
    public static let service = "passkey-approval"

    /// A request that waits for the person, and the Mac it came from.
    public struct Waiting: Identifiable {
        /// Unique on this phone, whatever ids the Macs choose.
        public let id = UUID()
        public let request: PasskeyRequest
        public let macName: String
        fileprivate let channel: any LinkChannel
    }

    /// Oldest first; the sheet shows one at a time.
    private var waiting: [Waiting] = []
    /// Face ID, or the answer, is under way for ``current``.
    public private(set) var answering = false
    @ObservationIgnored private let authenticator: any PasskeyAuthenticator
    @ObservationIgnored private let clock: any Clock<Duration>

    public init(authenticator: any PasskeyAuthenticator, clock: any Clock<Duration> = ContinuousClock()) {
        self.authenticator = authenticator
        self.clock = clock
    }

    /// What the sheet asks now.
    public var current: Waiting? { waiting.first }

    /// The account ``current`` is about; nil when this phone has no passkey for the site.
    public var account: String? { current.flatMap { authenticator.account(for: $0.request) } }

    /// Reads the service on `link` until its channel or the link closes. A Mac without it (an older
    /// one, or the switch off there) refuses, and nothing more is asked on that link.
    public func read(on link: any MacLink, macName: String) async {
        do {
            let channel = try await link.openChannel(service: Self.service, args: [:])
            defer { leave { $0.channel === channel } }
            while let message = try await channel.receive() {
                await hear(message, on: channel, macName: macName)
            }
            if let closed = channel.closedBy, closed.code != "eof" {
                log.info("passkeys closed: \(closed.code, privacy: .public)")
            }
        } catch {
            log.error("passkeys channel: \(String(describing: error), privacy: .public)")
        }
    }

    private func hear(_ message: Data, on channel: any LinkChannel, macName: String) async {
        guard let json = try? JSONSerialization.jsonObject(with: message) as? [String: Any],
              let id = json["id"] as? String else { return }
        switch json["t"] as? String {
        case "request":
            guard let request = PasskeyRequest(json: json) else {
                log.error("declining a passkey request this phone cannot answer")
                await decline(id, unavailable: true, on: channel)
                return
            }
            // A Mac has one request at a time: a new one replaces what it left here.
            leave { $0.channel === channel }
            let next = Waiting(request: request, macName: macName, channel: channel)
            waiting.append(next)
            let clock = self.clock
            Task { [weak self] in
                try? await clock.sleep(for: request.expiresIn)
                self?.leave { $0.id == next.id }
            }
        case "cancel":
            leave { $0.channel === channel && $0.request.id == id }
        default:
            break
        }
    }

    /// The person said yes to `asked`: Face ID, then the answer goes to its Mac.
    public func approve(_ asked: Waiting.ID) async {
        guard !answering, let now = current, now.id == asked else { return }
        answering = true
        let result: Result<[String: Any], PasskeyFailure>
        do {
            result = .success(try await authenticator.answer(now.request))
        } catch {
            result = .failure(error as? PasskeyFailure ?? .unavailable)
        }
        // Taken back while Face ID was up: nothing is sent, and `leave` already reset the sheet.
        guard current?.id == now.id else { return }
        switch result {
        case .success(let response):
            leave { $0.id == now.id }
            await send(["t": "answer", "id": now.request.id, "response": response], on: now.channel)
        case .failure(.cancelled):
            answering = false
        case .failure(.unavailable):
            leave { $0.id == now.id }
            await decline(now.request.id, unavailable: true, on: now.channel)
        }
    }

    /// The person said no to `asked`.
    public func decline(_ asked: Waiting.ID) async {
        guard let now = current, now.id == asked else { return }
        let unavailable = authenticator.account(for: now.request) == nil
        leave { $0.id == now.id }
        await decline(now.request.id, unavailable: unavailable, on: now.channel)
    }

    private func leave(_ gone: (Waiting) -> Bool) {
        let shown = current?.id
        waiting.removeAll(where: gone)
        if current?.id != shown { answering = false }
    }

    private func decline(_ id: String, unavailable: Bool, on channel: any LinkChannel) async {
        await send(["t": "decline", "id": id, "unavailable": unavailable], on: channel)
    }

    private func send(_ message: [String: Any], on channel: any LinkChannel) async {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        do {
            try await channel.send(data)
        } catch {
            log.error("passkey answer not sent: \(String(describing: error), privacy: .public)")
        }
    }
}
#endif
