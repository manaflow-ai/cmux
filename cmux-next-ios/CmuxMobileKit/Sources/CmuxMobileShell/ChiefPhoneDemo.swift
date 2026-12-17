#if os(iOS) && DEBUG
import CmuxMobileModel
import Foundation

/// DEBUG-only screenshot rig for Settings → Chief → Phone Number, like ``BillingDemo``: the real page
/// over an in-memory service, so captures show every state without a carrier or a signed-in Mac.
/// Compiled out of every shipping configuration.
///
/// `CMUX_MOBILE_CHIEF_PHONE_DEMO` picks the state: `notConfigured`, `off`, `provisioning`,
/// `activeUnverified`, `verifying`, `active`, `paused`, `macOffline`, `voicemail`, `failed`.
struct ChiefPhoneDemo {
    let state: String

    init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
        guard let state = environment["CMUX_MOBILE_CHIEF_PHONE_DEMO"], !state.isEmpty else { return nil }
        self.state = state
    }

    @MainActor
    func makeService(now: Date = Date()) -> DemoChiefPhoneService {
        DemoChiefPhoneService(state: state, now: now)
    }
}

/// The rig's service: one account's number, owner and calls, changed by the page's actions as the
/// mobile API would change them.
@MainActor
final class DemoChiefPhoneService: ChiefPhoneService {
    static let number = "+14155550142"
    static let ownerMasked = "+1 •••-•••-0187"

    private var current: ChiefPhoneStatus
    private let fails: Bool

    init(state: String, now: Date) {
        fails = state == "failed"
        current = Self.status(state, now: now)
    }

    static func status(_ state: String, now: Date) -> ChiefPhoneStatus {
        func ago(_ minutes: Double) -> String { ChiefPhoneStatus.stamp(now.addingTimeInterval(-minutes * 60)) }
        let verified = ChiefPhoneStatus.Owner(numberMasked: ownerMasked, verified: true)
        let recent = [
            ChiefPhoneStatus.Call(id: "c1", at: ago(42), kind: .answered, seconds: 184),
            ChiefPhoneStatus.Call(id: "c2", at: ago(60 * 5), kind: .answered, seconds: 62),
            ChiefPhoneStatus.Call(id: "c3", at: ago(60 * 26), kind: .refused, seconds: 0),
        ]
        let online = ChiefPhoneStatus.Mac(online: true)
        let offline = ChiefPhoneStatus.Mac(online: false, reason: "sleep")
        switch state {
        case "notConfigured":
            return ChiefPhoneStatus(configured: false, state: .off)
        case "provisioning":
            return ChiefPhoneStatus(configured: true, provider: "sim", state: .provisioning, mac: online)
        case "activeUnverified":
            return ChiefPhoneStatus(configured: true, provider: "sim", state: .active, number: number, mac: online)
        case "verifying":
            return ChiefPhoneStatus(configured: true, provider: "sim", state: .active, number: number,
                                    owner: .init(numberMasked: ownerMasked, verified: false),
                                    verify: .init(code: "482913", expiresAt: ChiefPhoneStatus.stamp(now.addingTimeInterval(600))),
                                    mac: online)
        case "active":
            return ChiefPhoneStatus(configured: true, provider: "sim", state: .active, number: number, owner: verified,
                                    mac: online, recent: recent)
        case "paused":
            return ChiefPhoneStatus(configured: true, provider: "sim", state: .paused, number: number, owner: verified,
                                    mac: online, recent: recent)
        case "macOffline":
            return ChiefPhoneStatus(configured: true, provider: "sim", state: .active, number: number, owner: verified,
                                    mac: offline, recent: recent)
        case "voicemail":
            return ChiefPhoneStatus(configured: true, provider: "sim", state: .active, number: number, owner: verified,
                                    mac: offline, voicemail: .init(waiting: 2),
                                    recent: [ChiefPhoneStatus.Call(id: "v1", at: ago(8), kind: .voicemail, seconds: 42),
                                             ChiefPhoneStatus.Call(id: "v2", at: ago(95), kind: .voicemail, seconds: 17)] + recent)
        default:
            return ChiefPhoneStatus(configured: true, provider: "sim", state: .off, mac: online)
        }
    }

    func status() async throws -> ChiefPhoneStatus {
        if fails { throw ChiefPhoneProblem.unavailable }
        return current
    }

    func getNumber(areaCode: String?) async throws -> ChiefPhoneStatus {
        guard current.number == nil else { throw ChiefPhoneProblem.hasNumber }
        current.state = .active
        current.number = Self.number
        return current
    }

    func releaseNumber() async throws {
        current = ChiefPhoneStatus(configured: true, provider: current.provider, state: .off, mac: current.mac)
    }

    func setEnabled(_ enabled: Bool) async throws {
        current.state = enabled ? .active : .paused
    }

    func startOwnerVerification(number: String) async throws -> ChiefPhoneStatus.Verify {
        let verify = ChiefPhoneStatus.Verify(code: "482913", expiresAt: ChiefPhoneStatus.stamp(Date().addingTimeInterval(600)))
        current.owner = .init(numberMasked: "+1 •••-•••-" + String(number.suffix(4)), verified: false)
        current.verify = verify
        return verify
    }

    func removeOwner() async throws {
        current.owner = nil
        current.verify = nil
    }

    func voicemails() async throws -> [ChiefPhoneVoicemail] {
        current.recent.filter { $0.kind == .voicemail }.prefix(current.voicemail.waiting).map {
            ChiefPhoneVoicemail(id: $0.id, at: $0.at, seconds: $0.seconds, fromMasked: Self.ownerMasked)
        }
    }
}
#endif
