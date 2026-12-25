import CmuxNextCompat
import CmuxNextKeepAwake
import CmuxNextMobile
import CmuxNextSettings
import CmuxNextWakeups
import Foundation
import Observation

/// Starting cmux from a phone (`mobile.startFromPhone`, on by default since T45; cmux-next-ios PROTOCOL.md and SECURITY.md
/// "Starting cmux from a phone") and the phone-link keep-awake (`phone.keepAwakeWhileConnected`), for
/// ``IPhoneHostService``: the login item follows the setting while it applies, Settings > Mobile says where it
/// stands and what sleep means, and a phone's last link counts two more minutes.
@MainActor @Observable
final class IPhoneHostStandby {
    /// What this build has for it: the folder of the standby key and `standby.json` (per bundle id) and the
    /// login item. A nil part: this build (or test) cannot.
    struct Setup {
        var directory: URL?
        var agent: MobileStandbyAgent?

        /// The app's own: the folder `cmux-mobile-host standby --bundle-id` reads, and the bundled login item.
        static func app(bundleID: String?) -> Setup {
            Setup(directory: bundleID.map {
                MobileHostStandby.directory(home: FileManager.default.homeDirectoryForCurrentUser, bundleID: $0)
            }, agent: MobileStandbyAgent.app())
        }
    }

    /// The service this belongs to (it owns this object): its setting, account and hostd.
    @ObservationIgnored private weak var host: IPhoneHostService?
    @ObservationIgnored private var following: Task<Void, Never>?
    /// `mobile.startFromPhone` as last read.
    @ObservationIgnored private(set) var setting = false
    /// An account was signed in at some point this launch: before that, none may be a session still restoring,
    /// which must not take the login item away.
    @ObservationIgnored private var accountSeen = false
    /// Whether starting cmux from a phone applies now (the setting, iPhone connections on, signed in, not
    /// removed); nil until first applied.
    internal(set) var applies: Bool?
    /// The login item as the last ``apply()`` left it.
    internal(set) var agentStatus: MobileStandbyAgent.Status = .off
    /// Reads Wake for network access for the sleep line; tests give their own.
    @ObservationIgnored var wakeForNetworkAccess: @MainActor () -> Bool? = { WakeForNetworkAccess.current() }
    /// Where a phone link holds off idle sleep (`phone.keepAwakeWhileConnected`); tests record it instead.
    @ObservationIgnored var setPhoneLinked: @MainActor (Bool) -> Void = { KeepAwakeService.shared.setPhoneLinked($0) }
    /// The two minutes a phone's last link still counts (a relink after a network change finds the Mac awake).
    @ObservationIgnored var linkGrace = DemandTimer(owner: "iphone.phoneLinkGrace")
    /// A login item macOS did not take is registered again after this, while the setting applies (no "turn it off
    /// and on" for the person; hostd retries its own part the same way).
    static let agentRetryDelay: Duration = .seconds(30)
    @ObservationIgnored var agentRetry = DemandTimer(owner: "iphone.standbyAgentRetry")
    /// A login item macOS did not answer for (``MobileStandbyAgent/Status/unknown``) is looked at again after this.
    static let agentUnknownRetryDelay: Duration = .seconds(300)
    /// What the login item should be next, while ``agentRun`` still waits for macOS; the newest wish wins.
    @ObservationIgnored private var agentWanted: Bool?
    @ObservationIgnored private var agentRun: Task<Void, Never>?
    /// Whether no question to macOS is out (tests wait for it).
    var isAgentSettled: Bool { agentRun == nil }
    @ObservationIgnored private var linked = false
    @ObservationIgnored private var linkGeneration: UInt64 = 0

    /// Follows `mobile.startFromPhone` for `host`: every writer (the Settings page, `cmux settings`, cmux.json)
    /// reaches it.
    func follow(_ read: @escaping @MainActor @Sendable () -> Bool, host: IPhoneHostService) {
        self.host = host
        following?.cancel()
        // task-owner: lives as long as the app (stop() cancels it); one apply per settings change
        following = Task { [weak self] in
            for await on in ObservationStream(read) {
                guard let self else { return }
                setting = on
                apply()
            }
        }
    }

    /// The setting applies only with iPhone connections on for a signed-in account this Mac was not removed
    /// from. On: the login item is registered and hostd makes the standby key and `standby.json`. Off: the
    /// login item goes (the helper stops at once) and the files with it. A quit changes nothing here: the
    /// helper is what keeps the Mac listed after it.
    func apply() {
        guard let host, let setup = host.dependencies?.standby, setup.directory != nil || setup.agent != nil else { return }
        if host.account != nil { accountSeen = true }
        // Until the setting and the account are read, nothing changes: a launch must not drop the login item the
        // helper runs from while the session restores.
        guard host.allowedRead, accountSeen || !setting else { return }
        let applies = setting && host.allowed && host.account != nil && !host.removed
        guard applies != self.applies else { return }
        self.applies = applies
        if setup.agent != nil { agentStatus = .checking }
        applyAgent(applies)
        let supervisor = host.supervisor
        let directory = setup.directory
        // task-owner: one actor hop per change; the supervisor replays the newest to each hostd
        Task { await supervisor.setStandby(enabled: applies, directory: directory) }
    }

    /// Registers or removes the login item, and while the setting applies registers it again on its own after a
    /// failure (``agentRetryDelay``) until macOS takes it or the setting stops applying. The launch and the person's
    /// change never wait for macOS: the answer comes later, one question at a time.
    private func applyAgent(_ on: Bool) {
        agentRetry.cancel()
        guard let agent = host?.dependencies?.standby.agent else { return }
        agentWanted = on
        guard agentRun == nil else { return }
        // task-owner: `agentRun`, one at a time; it ends when no newer wish is left, and stop() cancels it
        agentRun = Task { [weak self] in
            while let on = self?.takeAgentWish() {
                let status = await agent.apply(on)
                guard !Task.isCancelled else { return }
                self?.agentAnswered(status, on: on)
            }
            guard !Task.isCancelled else { return } // `agentRun` is the new start's by now
            self?.agentRun = nil
        }
    }

    /// The newest wish, once. A run that was stopped gets none: a wish made since belongs to the new start's run.
    private func takeAgentWish() -> Bool? {
        guard !Task.isCancelled else { return nil }
        defer { agentWanted = nil }
        return agentWanted
    }

    private func agentAnswered(_ status: MobileStandbyAgent.Status, on: Bool) {
        guard agentWanted == nil else { return }
        let before = agentStatus
        agentStatus = status
        switch status {
        case .failed where on:
            retryAgent(on, after: Self.agentRetryDelay, reason: "the standby login item failed to register")
        case .unknown:
            if before != .unknown {
                host?.logger.notice("macOS did not answer about the login item that starts cmux from a phone; nothing changed, asking again later")
            }
            retryAgent(on, after: Self.agentUnknownRetryDelay, reason: "macOS did not answer about the standby login item")
        default:
            break
        }
    }

    private func retryAgent(_ on: Bool, after delay: Duration, reason: String) {
        agentRetry.schedule(after: delay, reason: reason) { @MainActor [weak self] in
            guard let self, applies == on else { return }
            applyAgent(on)
        }
    }

    /// hostd's first phone linked, or its last one went: a link counts for two more minutes after it ends.
    func phoneLinksChanged(linked now: Bool) {
        linkGeneration &+= 1
        linkGrace.cancel()
        if now {
            linked = true
            setPhoneLinked(true)
            return
        }
        guard linked else { return }
        let generation = linkGeneration
        linkGrace.schedule(after: .seconds(120), reason: "a phone's last link ended") { @MainActor [weak self] in
            guard let self, linkGeneration == generation else { return }
            linked = false
            setPhoneLinked(false)
        }
    }

    /// The app is stopping: no more follows, and no phone holds the Mac awake. The login item stays as the
    /// setting says.
    func stop() {
        following?.cancel()
        // A question without its answer yet: the next start asks again, also when the choice is the same.
        if agentRun != nil || agentRetry.isScheduled { applies = nil }
        agentRetry.cancel()
        agentWanted = nil
        agentRun?.cancel()
        agentRun = nil
        linkGeneration &+= 1
        linkGrace.cancel()
        linked = false
        setPhoneLinked(false)
    }

    /// The Mobile card's lines (`standby` in its page JSON): where starting cmux from a phone stands while it
    /// applies, and what a sleeping Mac means while phones may connect.
    func page(allowed: Bool, reported: MobileHostStandby?) -> JSONValue {
        [
            "title": .string(IPhoneHostStrings.standbyTitle),
            "line": line(reported: reported).map(JSONValue.string) ?? .null,
            "state": stateName(reported: reported).map(JSONValue.string) ?? .null,
            "sleep_title": .string(IPhoneHostStrings.sleepTitle),
            "sleep": allowed ? .string(Self.sleepText(wakeForNetworkAccess: wakeForNetworkAccess())) : .null,
        ]
    }

    /// hostd's failures that no retry fixes: this build has no standby folder or no app bundle to start.
    static let unsupportedReasons: Set<String> = ["no_standby_dir", "no_app"]

    /// The standby line, with the last phone that asked; nil while the setting does not apply. A failure that passes
    /// says cmux keeps trying (it does: ``applyAgent(_:)`` here, `standby_setup.rs` in hostd); one no retry fixes says
    /// this copy of cmux can't.
    func line(reported: MobileHostStandby?) -> String? {
        guard applies == true else { return nil }
        switch agentStatus {
        case .needsApproval: return IPhoneHostStrings.standbyNeedsApproval
        case .notInBuild: return IPhoneHostStrings.standbyUnsupported
        case .failed: return IPhoneHostStrings.standbyFailed
        case .checking: return nil
        case .unknown: return IPhoneHostStrings.standbyUnknown
        case .off, .on: break
        }
        if reported?.state == .failed {
            return Self.unsupportedReasons.contains(reported?.reason ?? "") ? IPhoneHostStrings.standbyUnsupported : IPhoneHostStrings.standbyFailed
        }
        guard let wake = reported?.lastWake, !wake.name.isEmpty else { return IPhoneHostStrings.standbyOn }
        let last = wake.result == .refused
            ? IPhoneHostStrings.standbyLastRefused(wake.name) : IPhoneHostStrings.standbyLastStarted(wake.name)
        return "\(IPhoneHostStrings.standbyOn) \(last)"
    }

    /// `on`, `needs_approval`, `failed` (cmux keeps trying), `unknown` (macOS does not answer) or `unsupported` (this
    /// build can't) while the setting applies; nil otherwise and until macOS first answered (the page's data attribute).
    func stateName(reported: MobileHostStandby?) -> String? {
        guard applies == true else { return nil }
        switch agentStatus {
        case .needsApproval: return "needs_approval"
        case .notInBuild: return "unsupported"
        case .failed: return "failed"
        case .checking: return nil
        case .unknown: return "unknown"
        case .off, .on:
            guard reported?.state == .failed else { return "on" }
            return Self.unsupportedReasons.contains(reported?.reason ?? "") ? "unsupported" : "failed"
        }
    }

    /// A sleeping Mac, said plainly: a phone cannot wake it or start cmux on it; Wake for network access as the Mac
    /// has it. A fact about sleep, not a connection state; Stay Awake While a Phone Is Connected (Settings > Sessions,
    /// `phone.keepAwakeWhileConnected`) is what keeps the Mac out of it.
    static func sleepText(wakeForNetworkAccess: Bool?) -> String {
        switch wakeForNetworkAccess {
        case true?: "\(IPhoneHostStrings.sleepNoWake) \(IPhoneHostStrings.sleepWompOn)"
        case false?: "\(IPhoneHostStrings.sleepNoWake) \(IPhoneHostStrings.sleepWompOff)"
        case nil: IPhoneHostStrings.sleepNoWake
        }
    }
}
