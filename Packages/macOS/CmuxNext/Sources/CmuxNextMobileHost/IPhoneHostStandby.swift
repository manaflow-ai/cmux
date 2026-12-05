import CmuxNextCompat
import CmuxNextKeepAwake
import CmuxNextMobile
import CmuxNextSettings
import CmuxNextWakeups
import Foundation
import Observation

/// Starting cmux from a phone (`mobile.startFromPhone`, off by default; cmux-next-ios PROTOCOL.md and SECURITY.md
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
        if let agent = setup.agent { agentStatus = agent.apply(applies) }
        let supervisor = host.supervisor
        let directory = setup.directory
        // task-owner: one actor hop per change; the supervisor replays the newest to each hostd
        Task { await supervisor.setStandby(enabled: applies, directory: directory) }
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

    /// The standby line, with the last phone that asked; nil while the setting does not apply.
    func line(reported: MobileHostStandby?) -> String? {
        guard applies == true else { return nil }
        switch agentStatus {
        case .needsApproval: return IPhoneHostStrings.standbyNeedsApproval
        case .failed, .notInBuild: return IPhoneHostStrings.standbyFailed
        case .off, .on: break
        }
        if reported?.state == .failed { return IPhoneHostStrings.standbyFailed }
        guard let wake = reported?.lastWake, !wake.name.isEmpty else { return IPhoneHostStrings.standbyOn }
        let last = wake.result == .refused
            ? IPhoneHostStrings.standbyLastRefused(wake.name) : IPhoneHostStrings.standbyLastStarted(wake.name)
        return "\(IPhoneHostStrings.standbyOn) \(last)"
    }

    /// `on`, `needs_approval` or `failed` while the setting applies; nil otherwise (the page's data attribute).
    func stateName(reported: MobileHostStandby?) -> String? {
        guard applies == true else { return nil }
        switch agentStatus {
        case .needsApproval: return "needs_approval"
        case .failed, .notInBuild: return "failed"
        case .off, .on: return reported?.state == .failed ? "failed" : "on"
        }
    }

    /// A sleeping Mac, said plainly: a phone cannot reach or wake it; Wake for network access as the Mac has it.
    static func sleepText(wakeForNetworkAccess: Bool?) -> String {
        switch wakeForNetworkAccess {
        case true?: "\(IPhoneHostStrings.sleepUnreachable) \(IPhoneHostStrings.sleepWompOn)"
        case false?: "\(IPhoneHostStrings.sleepUnreachable) \(IPhoneHostStrings.sleepWompOff)"
        case nil: IPhoneHostStrings.sleepUnreachable
        }
    }
}
